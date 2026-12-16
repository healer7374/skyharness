from __future__ import annotations

import asyncio
import ctypes
import io
import os
import sys
import time
from collections.abc import AsyncIterator
from pathlib import Path

import mss
from PIL import Image, ImageDraw

from ..core.config import PrivacyConfig
from ..core.geometry import DisplayGeometry, ScreenRect
from ..core.models import CapturedFrame, ScreenFrameMetadata
from .adaptive_filter import AdaptiveFrameFilter, FrameRefreshSignal


def enable_per_monitor_dpi_awareness() -> None:
    """Enables Per-Monitor V2 DPI awareness on Windows so mss, UIA, SendInput, and Qt
    share consistent physical pixel coordinates across mixed-DPI monitors."""
    if sys.platform != "win32":
        return
    try:
        # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    except Exception:
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            pass


def find_privacy_window_rects(excluded_processes: list[str]) -> list[ScreenRect]:
    """Enumerates visible top-level Windows windows belonging to privacy-blacklisted executables
    (e.g. 1Password.exe, KeePassXC.exe, Bitwarden.exe) so their screen areas are masked locally."""
    if sys.platform != "win32" or not excluded_processes:
        return []

    excluded_lower = {p.lower() for p in excluded_processes}
    user32 = ctypes.windll.user32
    kernel32 = ctypes.windll.kernel32
    dwmapi = getattr(ctypes.windll, "dwmapi", None)

    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    DWMWA_EXTENDED_FRAME_BOUNDS = 9

    class RECT(ctypes.Structure):
        _fields_ = [
            ("left", ctypes.c_long),
            ("top", ctypes.c_long),
            ("right", ctypes.c_long),
            ("bottom", ctypes.c_long),
        ]

    rects: list[ScreenRect] = []
    EnumWindowsProc = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)

    def callback(hwnd: int, _lparam: int) -> bool:
        if not user32.IsWindowVisible(hwnd) or user32.IsIconic(hwnd):
            return True
        pid = ctypes.c_ulong(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value == 0 or pid.value == os.getpid():
            return True

        handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid.value)
        if not handle:
            return True
        try:
            buf = ctypes.create_unicode_buffer(512)
            size = ctypes.c_ulong(512)
            if kernel32.QueryFullProcessImageNameW(handle, 0, buf, ctypes.byref(size)):
                exe_name = Path(buf.value).name.lower()
                if exe_name in excluded_lower:
                    rect = RECT()
                    got_rect = False
                    if dwmapi is not None:
                        hr = dwmapi.DwmGetWindowAttribute(
                            hwnd,
                            DWMWA_EXTENDED_FRAME_BOUNDS,
                            ctypes.byref(rect),
                            ctypes.sizeof(rect),
                        )
                        got_rect = hr == 0
                    if not got_rect:
                        got_rect = bool(user32.GetWindowRect(hwnd, ctypes.byref(rect)))
                    if got_rect and rect.right > rect.left and rect.bottom > rect.top:
                        rects.append(
                            ScreenRect(
                                x=float(rect.left),
                                y=float(rect.top),
                                width=float(rect.right - rect.left),
                                height=float(rect.bottom - rect.top),
                            )
                        )
        finally:
            kernel32.CloseHandle(handle)
        return True

    user32.EnumWindows(EnumWindowsProc(callback), 0)
    return rects


def apply_privacy_masks(
    image: Image.Image,
    display_frame: ScreenRect,
    blocked_rects: list[ScreenRect],
) -> tuple[Image.Image, int]:
    """Paints opaque local privacy masks over any blacklisted window regions intersecting
    `display_frame` BEFORE resizing or JPEG encoding so sensitive pixels never leave the device."""
    if not blocked_rects:
        return image, 0

    masked = image.copy()
    draw = ImageDraw.Draw(masked)
    masked_count = 0

    img_w, img_h = masked.size
    scale_x = img_w / max(display_frame.width, 1.0)
    scale_y = img_h / max(display_frame.height, 1.0)

    for rect in blocked_rects:
        left = max(rect.x, display_frame.x)
        top = max(rect.y, display_frame.y)
        right = min(rect.x + rect.width, display_frame.x + display_frame.width)
        bottom = min(rect.y + rect.height, display_frame.y + display_frame.height)
        if right <= left or bottom <= top:
            continue

        px_left = int(round((left - display_frame.x) * scale_x))
        px_top = int(round((top - display_frame.y) * scale_y))
        px_right = int(round((right - display_frame.x) * scale_x))
        px_bottom = int(round((bottom - display_frame.y) * scale_y))

        draw.rectangle([px_left, px_top, px_right, px_bottom], fill=(12, 14, 18))
        masked_count += 1

    return masked, masked_count


class ScreenCaptureService:
    """Captures Windows monitors via `mss` with local privacy-window pixel masking.
    SkyHarness's own overlay/HUD windows are hidden natively via `WDA_EXCLUDEFROMCAPTURE`."""

    def __init__(self) -> None:
        enable_per_monitor_dpi_awareness()

    def list_monitors(self) -> list[DisplayGeometry]:
        with mss.mss() as sct:
            geoms: list[DisplayGeometry] = []
            for idx, mon in enumerate(sct.monitors[1:], start=1):
                geoms.append(
                    DisplayGeometry(
                        display_id=idx,
                        global_frame=ScreenRect(
                            x=float(mon["left"]),
                            y=float(mon["top"]),
                            width=float(mon["width"]),
                            height=float(mon["height"]),
                        ),
                        scale_factor=1.0,
                    )
                )
            return geoms

    def virtual_desktop_bounds(self) -> ScreenRect:
        with mss.mss() as sct:
            mon = sct.monitors[0]
            return ScreenRect(
                x=float(mon["left"]),
                y=float(mon["top"]),
                width=float(mon["width"]),
                height=float(mon["height"]),
            )

    def capture_frame_sync(
        self,
        privacy: PrivacyConfig,
        max_dimension: int = 1280,
        jpeg_quality: int = 72,
    ) -> CapturedFrame:
        with mss.mss() as sct:
            monitors = sct.monitors
            mon_idx = privacy.monitor_index
            if mon_idx < 0 or mon_idx >= len(monitors):
                mon_idx = 1 if len(monitors) > 1 else 0
            mon = monitors[mon_idx]
            raw = sct.grab(mon)
            image = Image.frombytes("RGB", raw.size, raw.bgra, "raw", "BGRX")

            display_frame = ScreenRect(
                x=float(mon["left"]),
                y=float(mon["top"]),
                width=float(mon["width"]),
                height=float(mon["height"]),
            )

        blocked_rects = find_privacy_window_rects(privacy.excluded_processes)
        masked_image, masked_count = apply_privacy_masks(image, display_frame, blocked_rects)

        longest = max(masked_image.width, masked_image.height)
        if max_dimension > 0 and longest > max_dimension:
            ratio = max_dimension / float(longest)
            target_size = (
                max(2, int(round(masked_image.width * ratio))),
                max(2, int(round(masked_image.height * ratio))),
            )
            masked_image = masked_image.resize(target_size, Image.Resampling.LANCZOS)

        buf = io.BytesIO()
        masked_image.save(buf, format="JPEG", quality=min(max(jpeg_quality, 15), 95))
        jpeg_bytes = buf.getvalue()

        geometry = DisplayGeometry(
            display_id=mon_idx,
            global_frame=display_frame,
            scale_factor=1.0,
        )
        metadata = ScreenFrameMetadata(
            display_geometry=geometry,
            excluded_processes=list(privacy.excluded_processes),
            masked_window_count=masked_count,
            byte_count=len(jpeg_bytes),
        )
        return CapturedFrame(jpeg_bytes=jpeg_bytes, metadata=metadata)

    async def capture_frame(
        self,
        privacy: PrivacyConfig,
        max_dimension: int = 1280,
        jpeg_quality: int = 72,
    ) -> CapturedFrame:
        return await asyncio.to_thread(
            self.capture_frame_sync,
            privacy,
            max_dimension,
            jpeg_quality,
        )

    def capture_frame_if_changed_sync(
        self,
        privacy: PrivacyConfig,
        frame_filter: AdaptiveFrameFilter,
        timestamp: float,
        force_refresh: bool = False,
        max_dimension: int = 1024,
        jpeg_quality: int = 65,
    ) -> CapturedFrame | None:
        with mss.mss() as sct:
            monitors = sct.monitors
            mon_idx = privacy.monitor_index
            if mon_idx < 0 or mon_idx >= len(monitors):
                mon_idx = 1 if len(monitors) > 1 else 0
            mon = monitors[mon_idx]
            raw = sct.grab(mon)
            image = Image.frombytes("RGB", raw.size, raw.bgra, "raw", "BGRX")
            display_frame = ScreenRect(
                x=float(mon["left"]),
                y=float(mon["top"]),
                width=float(mon["width"]),
                height=float(mon["height"]),
            )

        blocked_rects = find_privacy_window_rects(privacy.excluded_processes)
        masked_image, masked_count = apply_privacy_masks(image, display_frame, blocked_rects)

        fp = AdaptiveFrameFilter.grayscale_fingerprint_16x16(masked_image)
        decision = frame_filter.evaluate(fp, timestamp=timestamp, force_refresh=force_refresh)
        if not decision.should_emit:
            return None

        longest = max(masked_image.width, masked_image.height)
        if max_dimension > 0 and longest > max_dimension:
            ratio = max_dimension / float(longest)
            target_size = (
                max(2, int(round(masked_image.width * ratio))),
                max(2, int(round(masked_image.height * ratio))),
            )
            masked_image = masked_image.resize(target_size, Image.Resampling.LANCZOS)

        buf = io.BytesIO()
        masked_image.save(buf, format="JPEG", quality=min(max(jpeg_quality, 15), 95))
        jpeg_bytes = buf.getvalue()

        geometry = DisplayGeometry(display_id=mon_idx, global_frame=display_frame, scale_factor=1.0)
        metadata = ScreenFrameMetadata(
            display_geometry=geometry,
            excluded_processes=list(privacy.excluded_processes),
            masked_window_count=masked_count,
            byte_count=len(jpeg_bytes),
        )
        return CapturedFrame(jpeg_bytes=jpeg_bytes, metadata=metadata)

    async def frame_stream(
        self,
        privacy: PrivacyConfig,
        fps: float = 1.0,
        max_dimension: int = 1024,
        jpeg_quality: int = 65,
        change_threshold: float = 6.0,
        idle_heartbeat_seconds: float = 5.0,
        refresh_signal: FrameRefreshSignal | None = None,
    ) -> AsyncIterator[CapturedFrame]:
        interval = 1.0 / min(max(fps, 0.2), 5.0)
        frame_filter = AdaptiveFrameFilter(
            change_threshold=change_threshold,
            idle_heartbeat_seconds=idle_heartbeat_seconds,
        )
        while True:
            force = await refresh_signal.consume_pending() if refresh_signal else False
            frame = await asyncio.to_thread(
                self.capture_frame_if_changed_sync,
                privacy,
                frame_filter,
                time.monotonic(),
                force,
                max_dimension,
                jpeg_quality,
            )
            if frame is not None:
                yield frame
            await asyncio.sleep(interval)
