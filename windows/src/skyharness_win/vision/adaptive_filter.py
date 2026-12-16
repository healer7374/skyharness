from __future__ import annotations

import asyncio
from dataclasses import dataclass

from PIL import Image


@dataclass(frozen=True)
class FrameFilterDecision:
    should_emit: bool
    reason: str  # initial, forcedRefresh, motionDetected, idleHeartbeat, skippedStatic
    mean_abs_diff: float


class AdaptiveFrameFilter:
    """Dual-rate adaptive frame differencing filter (1:1 parity with macOS `SkyVision`):
    - Emits at active FPS whenever visual change >= `change_threshold`
    - Drops down to `idle_heartbeat_seconds` (default 5s) when screen is static
    - Emits immediately when `force_refresh=True` (user speech / post-action)"""

    def __init__(self, change_threshold: float = 6.0, idle_heartbeat_seconds: float = 5.0) -> None:
        self.change_threshold = max(float(change_threshold), 0.5)
        self.idle_heartbeat_seconds = max(float(idle_heartbeat_seconds), 1.0)
        self._last_fp: bytes | None = None
        self._last_ts: float | None = None

    def evaluate(
        self,
        fingerprint: bytes,
        timestamp: float,
        force_refresh: bool = False,
    ) -> FrameFilterDecision:
        if self._last_fp is None or self._last_ts is None:
            self._last_fp = fingerprint
            self._last_ts = timestamp
            return FrameFilterDecision(True, "initial", 255.0)

        mad = self.mean_abs_diff(self._last_fp, fingerprint)
        if force_refresh:
            self._last_fp = fingerprint
            self._last_ts = timestamp
            return FrameFilterDecision(True, "forcedRefresh", mad)

        if mad >= self.change_threshold:
            self._last_fp = fingerprint
            self._last_ts = timestamp
            return FrameFilterDecision(True, "motionDetected", mad)

        if (timestamp - self._last_ts) >= self.idle_heartbeat_seconds:
            self._last_fp = fingerprint
            self._last_ts = timestamp
            return FrameFilterDecision(True, "idleHeartbeat", mad)

        return FrameFilterDecision(False, "skippedStatic", mad)

    def reset(self) -> None:
        self._last_fp = None
        self._last_ts = None

    @staticmethod
    def mean_abs_diff(lhs: bytes, rhs: bytes) -> float:
        n = min(len(lhs), len(rhs))
        if n == 0:
            return 255.0
        return sum(abs(lhs[i] - rhs[i]) for i in range(n)) / float(n)

    @staticmethod
    def grayscale_fingerprint_16x16(image: Image.Image) -> bytes:
        thumb = image.convert("L").resize((16, 16), Image.Resampling.BILINEAR)
        return thumb.tobytes()


class FrameRefreshSignal:
    """Async trigger allowing speech or action execution to request an immediate fresh frame."""

    def __init__(self) -> None:
        self._pending = False
        self._lock = asyncio.Lock()

    async def request_immediate_frame(self) -> None:
        async with self._lock:
            self._pending = True

    async def consume_pending(self) -> bool:
        async with self._lock:
            val = self._pending
            self._pending = False
            return val
