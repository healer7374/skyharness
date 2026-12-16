from __future__ import annotations

import asyncio
import math
import time
from collections.abc import Callable


class DoubleEscapeDetector:
    """Pure, unit-testable detector firing when `Esc` is pressed twice within `interval_ms`."""

    def __init__(self, interval_ms: int = 450) -> None:
        self.interval_seconds = max(interval_ms, 100) / 1000.0
        self._last_escape_ts: float | None = None

    def register_escape_press(self, timestamp: float) -> bool:
        if self._last_escape_ts is not None and (timestamp - self._last_escape_ts) <= self.interval_seconds:
            self._last_escape_ts = None
            return True
        self._last_escape_ts = timestamp
        return False

    def reset(self) -> None:
        self._last_escape_ts = None


class PhysicalTakeoverDetector:
    """Detects unscripted human mouse movement while SkyHarness is executing actions."""

    def __init__(
        self,
        movement_threshold_px: float = 48.0,
        synthetic_grace_window_seconds: float = 0.14,
    ) -> None:
        self.movement_threshold_px = max(movement_threshold_px, 8.0)
        self.synthetic_grace_window_seconds = max(synthetic_grace_window_seconds, 0.02)
        self._last_synth_point: tuple[float, float] | None = None
        self._last_synth_ts: float | None = None
        self._last_observed_point: tuple[float, float] | None = None

    def record_synthetic_move(self, x: float, y: float, timestamp: float) -> None:
        self._last_synth_point = (x, y)
        self._last_synth_ts = timestamp
        self._last_observed_point = (x, y)

    def observe_pointer_move(
        self,
        x: float,
        y: float,
        timestamp: float,
        is_agent_executing: bool,
    ) -> bool:
        prev = self._last_observed_point
        self._last_observed_point = (x, y)
        if not is_agent_executing:
            return False

        if (
            self._last_synth_ts is not None
            and (timestamp - self._last_synth_ts) <= self.synthetic_grace_window_seconds
            and self._last_synth_point is not None
        ):
            dist = math.hypot(x - self._last_synth_point[0], y - self._last_synth_point[1])
            if dist <= 12.0:
                return False

        if prev is None:
            return False
        return math.hypot(x - prev[0], y - prev[1]) >= self.movement_threshold_px

    def reset(self) -> None:
        self._last_synth_point = None
        self._last_synth_ts = None
        self._last_observed_point = None


class SafetyInterruptCoordinator:
    """Async lock-protected coordinator for double-Esc and physical mouse takeover."""

    def __init__(self, double_esc_interval_ms: int = 450, takeover_threshold_px: float = 48.0) -> None:
        self._lock = asyncio.Lock()
        self._escape = DoubleEscapeDetector(interval_ms=double_esc_interval_ms)
        self._takeover = PhysicalTakeoverDetector(movement_threshold_px=takeover_threshold_px)
        self._executing = False

    async def set_agent_executing(self, executing: bool) -> None:
        async with self._lock:
            self._executing = executing
            if not executing:
                self._takeover.reset()

    async def record_synthetic_move(self, x: float, y: float, timestamp: float) -> None:
        async with self._lock:
            self._takeover.record_synthetic_move(x, y, timestamp)

    async def handle_escape_press(self, timestamp: float) -> bool:
        async with self._lock:
            return self._escape.register_escape_press(timestamp)

    async def handle_pointer_move(self, x: float, y: float, timestamp: float) -> bool:
        async with self._lock:
            return self._takeover.observe_pointer_move(x, y, timestamp, self._executing)


class GlobalInterruptAndHotkeyMonitor:
    """Global Windows keyboard & mouse listener (via `pynput`) handling:
    - `Ctrl + Space`: Toggle live voice session
    - Hold Right `Alt`: Push-to-Talk turn
    - Double `Esc`: Global emergency stop
    - Physical mouse move during execution: Human takeover pause"""

    def __init__(
        self,
        coordinator: SafetyInterruptCoordinator,
        loop: asyncio.AbstractEventLoop,
        on_toggle_session: Callable[[], None] | None = None,
        on_push_to_talk: Callable[[bool], None] | None = None,
        on_emergency_stop: Callable[[], None] | None = None,
        on_human_takeover: Callable[[], None] | None = None,
    ) -> None:
        self._coordinator = coordinator
        self._loop = loop
        self.on_toggle_session = on_toggle_session
        self.on_push_to_talk = on_push_to_talk
        self.on_emergency_stop = on_emergency_stop
        self.on_human_takeover = on_human_takeover
        self._kb_listener = None
        self._mouse_listener = None
        self._ctrl_held = False
        self._right_alt_held = False

    def start(self) -> bool:
        try:
            from pynput import keyboard, mouse  # type: ignore[import-not-found]
        except Exception:
            return False

        def on_press(key: object) -> None:
            if key in (keyboard.Key.ctrl_l, keyboard.Key.ctrl_r):
                self._ctrl_held = True
            elif key == keyboard.Key.alt_r and not self._right_alt_held:
                self._right_alt_held = True
                if self.on_push_to_talk:
                    self._loop.call_soon_threadsafe(self.on_push_to_talk, True)
            elif key == keyboard.Key.space and self._ctrl_held:
                if self.on_toggle_session:
                    self._loop.call_soon_threadsafe(self.on_toggle_session)
            elif key == keyboard.Key.esc:
                now = time.monotonic()

                async def _check() -> None:
                    if await self._coordinator.handle_escape_press(now) and self.on_emergency_stop:
                        self.on_emergency_stop()

                asyncio.run_coroutine_threadsafe(_check(), self._loop)

        def on_release(key: object) -> None:
            if key in (keyboard.Key.ctrl_l, keyboard.Key.ctrl_r):
                self._ctrl_held = False
            elif key == keyboard.Key.alt_r and self._right_alt_held:
                self._right_alt_held = False
                if self.on_push_to_talk:
                    self._loop.call_soon_threadsafe(self.on_push_to_talk, False)

        def on_move(x: float, y: float) -> None:
            now = time.monotonic()

            async def _check_move() -> None:
                if await self._coordinator.handle_pointer_move(float(x), float(y), now) and self.on_human_takeover:
                    self.on_human_takeover()

            asyncio.run_coroutine_threadsafe(_check_move(), self._loop)

        self._kb_listener = keyboard.Listener(on_press=on_press, on_release=on_release)
        self._mouse_listener = mouse.Listener(on_move=on_move)
        self._kb_listener.start()
        self._mouse_listener.start()
        return True

    def stop(self) -> None:
        if self._kb_listener is not None:
            self._kb_listener.stop()
            self._kb_listener = None
        if self._mouse_listener is not None:
            self._mouse_listener.stop()
            self._mouse_listener = None
