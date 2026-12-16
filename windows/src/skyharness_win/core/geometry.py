from __future__ import annotations

from dataclasses import asdict, dataclass
from typing import Any


@dataclass(frozen=True)
class NormalizedPoint:
    """Point in unified [0, 1000] model coordinates (top-left origin)."""

    x: float
    y: float

    SCALE: float = 1000.0

    def __post_init__(self) -> None:
        object.__setattr__(self, "x", min(max(float(self.x), 0.0), self.SCALE))
        object.__setattr__(self, "y", min(max(float(self.y), 0.0), self.SCALE))

    def to_dict(self) -> dict[str, float]:
        return {"x": self.x, "y": self.y}


@dataclass(frozen=True)
class NormalizedRect:
    """Rectangle in unified [0, 1000] model coordinates (top-left origin)."""

    x: float
    y: float
    width: float
    height: float

    SCALE: float = 1000.0

    def __post_init__(self) -> None:
        cx = min(max(float(self.x), 0.0), self.SCALE)
        cy = min(max(float(self.y), 0.0), self.SCALE)
        cw = min(max(float(self.width), 0.0), self.SCALE - cx)
        ch = min(max(float(self.height), 0.0), self.SCALE - cy)
        object.__setattr__(self, "x", cx)
        object.__setattr__(self, "y", cy)
        object.__setattr__(self, "width", cw)
        object.__setattr__(self, "height", ch)

    @property
    def center(self) -> NormalizedPoint:
        return NormalizedPoint(self.x + self.width / 2.0, self.y + self.height / 2.0)

    def to_dict(self) -> dict[str, float]:
        return {"x": self.x, "y": self.y, "width": self.width, "height": self.height}


@dataclass(frozen=True)
class ScreenRect:
    """Physical screen-space rectangle in Windows virtual desktop coordinates."""

    x: float
    y: float
    width: float
    height: float

    def to_dict(self) -> dict[str, float]:
        return asdict(self)


@dataclass(frozen=True)
class DisplayGeometry:
    """Describes a Windows monitor or captured window in virtual desktop pixel coordinates."""

    display_id: int
    global_frame: ScreenRect
    scale_factor: float = 1.0

    @property
    def pixel_width(self) -> int:
        return max(1, int(round(self.global_frame.width)))

    @property
    def pixel_height(self) -> int:
        return max(1, int(round(self.global_frame.height)))

    def to_dict(self) -> dict[str, Any]:
        return {
            "displayID": self.display_id,
            "globalFrame": self.global_frame.to_dict(),
            "scaleFactor": self.scale_factor,
        }


class CoordinateMapper:
    """Maps between [0, 1000] normalized coordinates, Windows virtual desktop pixels,
    Win32 SendInput absolute [0, 65535] coordinates, and Qt overlay widget coordinates."""

    @staticmethod
    def normalized_to_virtual_pixel(
        point: NormalizedPoint,
        geometry: DisplayGeometry,
    ) -> tuple[int, int]:
        gx = geometry.global_frame.x + (point.x / NormalizedPoint.SCALE) * geometry.global_frame.width
        gy = geometry.global_frame.y + (point.y / NormalizedPoint.SCALE) * geometry.global_frame.height
        return (int(round(gx)), int(round(gy)))

    @staticmethod
    def virtual_pixel_to_normalized(
        x: float,
        y: float,
        geometry: DisplayGeometry,
    ) -> NormalizedPoint:
        if geometry.global_frame.width <= 0 or geometry.global_frame.height <= 0:
            return NormalizedPoint(0.0, 0.0)
        nx = ((x - geometry.global_frame.x) / geometry.global_frame.width) * NormalizedPoint.SCALE
        ny = ((y - geometry.global_frame.y) / geometry.global_frame.height) * NormalizedPoint.SCALE
        return NormalizedPoint(nx, ny)

    @staticmethod
    def virtual_rect_to_normalized(
        rect: ScreenRect,
        geometry: DisplayGeometry,
    ) -> NormalizedRect:
        if geometry.global_frame.width <= 0 or geometry.global_frame.height <= 0:
            return NormalizedRect(0.0, 0.0, 0.0, 0.0)
        nx = ((rect.x - geometry.global_frame.x) / geometry.global_frame.width) * NormalizedRect.SCALE
        ny = ((rect.y - geometry.global_frame.y) / geometry.global_frame.height) * NormalizedRect.SCALE
        nw = (rect.width / geometry.global_frame.width) * NormalizedRect.SCALE
        nh = (rect.height / geometry.global_frame.height) * NormalizedRect.SCALE
        return NormalizedRect(nx, ny, nw, nh)

    @staticmethod
    def virtual_pixel_to_sendinput_abs(
        x: int,
        y: int,
        virtual_screen: ScreenRect,
    ) -> tuple[int, int]:
        """Converts virtual desktop pixel (possibly negative on multi-monitor setups) into
        Win32 `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK` [0, 65535] range."""
        w = max(1.0, virtual_screen.width - 1.0)
        h = max(1.0, virtual_screen.height - 1.0)
        ax = int(round(((x - virtual_screen.x) * 65535.0) / w))
        ay = int(round(((y - virtual_screen.y) * 65535.0) / h))
        return (min(max(ax, 0), 65535), min(max(ay, 0), 65535))

    @staticmethod
    def normalized_rect_to_widget_rect(
        rect: NormalizedRect,
        widget_width: float,
        widget_height: float,
    ) -> tuple[float, float, float, float]:
        vx = (rect.x / NormalizedRect.SCALE) * widget_width
        vy = (rect.y / NormalizedRect.SCALE) * widget_height
        vw = (rect.width / NormalizedRect.SCALE) * widget_width
        vh = (rect.height / NormalizedRect.SCALE) * widget_height
        return (vx, vy, vw, vh)

    @staticmethod
    def normalized_point_to_widget_point(
        point: NormalizedPoint,
        widget_width: float,
        widget_height: float,
    ) -> tuple[float, float]:
        vx = (point.x / NormalizedPoint.SCALE) * widget_width
        vy = (point.y / NormalizedPoint.SCALE) * widget_height
        return (vx, vy)
