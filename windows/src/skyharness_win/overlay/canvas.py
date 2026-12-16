from __future__ import annotations

import ctypes
import math
import sys

from ..core.geometry import CoordinateMapper
from ..core.models import AnnotationItem, AnnotationStyle

WDA_EXCLUDEFROMCAPTURE = 0x00000011


def exclude_hwnd_from_capture(hwnd: int) -> bool:
    """Marks a Windows HWND invisible to DXGI/GDI/mss screen capture (Windows 10 2004+ / 11)
    while keeping it visible on the user's physical display — preventing self-capture loops."""
    if sys.platform != "win32" or not hwnd:
        return False
    try:
        return bool(ctypes.windll.user32.SetWindowDisplayAffinity(ctypes.c_void_p(hwnd), WDA_EXCLUDEFROMCAPTURE))
    except Exception:
        return False


def _build_canvas_class():  # type: ignore[no-untyped-def]
    from PySide6 import QtCore, QtGui, QtWidgets

    class AnnotationCanvasWindow(QtWidgets.QWidget):
        """Full-screen transparent click-through overlay rendering highlight boxes, arrows,
        labels, and click ripples on top of all Windows applications."""

        def __init__(self) -> None:
            super().__init__()
            self._items: dict[str, AnnotationItem] = {}
            self._timers: dict[str, QtCore.QTimer] = {}
            self._pulse_phase: float = 0.0

            self.setWindowFlags(
                QtCore.Qt.WindowType.FramelessWindowHint
                | QtCore.Qt.WindowType.WindowStaysOnTopHint
                | QtCore.Qt.WindowType.Tool
                | QtCore.Qt.WindowType.WindowTransparentForInput
                | QtCore.Qt.WindowType.WindowDoesNotAcceptFocus
            )
            self.setAttribute(QtCore.Qt.WidgetAttribute.WA_TranslucentBackground, True)
            self.setAttribute(QtCore.Qt.WidgetAttribute.WA_TransparentForMouseEvents, True)
            self.setAttribute(QtCore.Qt.WidgetAttribute.WA_ShowWithoutActivating, True)

            self._anim_timer = QtCore.QTimer(self)
            self._anim_timer.setInterval(40)
            self._anim_timer.timeout.connect(self._tick_animation)

        def attach_to_primary_screen(self) -> None:
            screen = QtWidgets.QApplication.primaryScreen()
            if screen is not None:
                self.setGeometry(screen.geometry())
            self.show()
            exclude_hwnd_from_capture(int(self.winId()))

        def attach_to_geometry(self, geometry: object) -> None:
            """Dynamically repositions the single click-through overlay window to match
            the active captured `DisplayGeometry` across multi-monitor setups."""
            frame = getattr(geometry, "global_frame", None)
            if frame is None:
                self.attach_to_primary_screen()
                return
            dpr = max(1.0, float(self.devicePixelRatioF()))
            rect = QtCore.QRect(
                int(round(frame.x / dpr)),
                int(round(frame.y / dpr)),
                max(100, int(round(frame.width / dpr))),
                max(100, int(round(frame.height / dpr))),
            )
            if self.geometry() != rect:
                self.setGeometry(rect)
            self.show()
            exclude_hwnd_from_capture(int(self.winId()))

        def show_annotation(self, item: AnnotationItem) -> None:
            if not self.isVisible():
                self.attach_to_primary_screen()

            existing_timer = self._timers.pop(item.id, None)
            if existing_timer is not None:
                existing_timer.stop()

            self._items[item.id] = item
            if item.ttl_seconds and item.ttl_seconds > 0:
                timer = QtCore.QTimer(self)
                timer.setSingleShot(True)
                timer.timeout.connect(lambda iid=item.id: self.remove_annotation(iid))
                timer.start(int(item.ttl_seconds * 1000))
                self._timers[item.id] = timer

            if not self._anim_timer.isActive():
                self._anim_timer.start()
            self.update()

        def remove_annotation(self, item_id: str) -> None:
            timer = self._timers.pop(item_id, None)
            if timer is not None:
                timer.stop()
            self._items.pop(item_id, None)
            if not self._items:
                self._anim_timer.stop()
            self.update()

        def clear_all(self) -> None:
            for timer in self._timers.values():
                timer.stop()
            self._timers.clear()
            self._items.clear()
            self._anim_timer.stop()
            self.update()

        def _tick_animation(self) -> None:
            self._pulse_phase = (self._pulse_phase + 0.14) % (2.0 * math.pi)
            self.update()

        def paintEvent(self, _event: QtGui.QPaintEvent) -> None:  # noqa: N802
            if not self._items:
                return
            painter = QtGui.QPainter(self)
            painter.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing, True)
            w, h = float(self.width()), float(self.height())
            pulse = 0.5 + 0.5 * math.sin(self._pulse_phase)

            for item in self._items.values():
                color = QtGui.QColor(item.color_hex)
                if not color.isValid():
                    color = QtGui.QColor("#38BDF8")

                vx, vy, vw, vh = CoordinateMapper.normalized_rect_to_widget_rect(item.rect, w, h)
                vw = max(vw, 24.0)
                vh = max(vh, 24.0)
                cx, cy = vx + vw / 2.0, vy + vh / 2.0

                if item.style == AnnotationStyle.HIGHLIGHT:
                    fill = QtGui.QColor(color)
                    fill.setAlphaF(0.08 + 0.10 * pulse)
                    painter.setBrush(fill)
                    painter.setPen(QtGui.QPen(color, 3.0))
                    painter.drawRoundedRect(QtCore.QRectF(vx, vy, vw, vh), 10.0, 10.0)
                    if item.label:
                        self._draw_badge(painter, item.label, cx, max(24.0, vy - 18.0), color)

                elif item.style == AnnotationStyle.ARROW:
                    origin = item.from_point or item.rect.center
                    fx, fy = CoordinateMapper.normalized_point_to_widget_point(origin, w, h)
                    pen = QtGui.QPen(color, 3.5, QtCore.Qt.PenStyle.SolidLine, QtCore.Qt.PenCapStyle.RoundCap)
                    painter.setPen(pen)
                    painter.drawLine(QtCore.QPointF(fx, fy), QtCore.QPointF(cx, cy))

                    angle = math.atan2(cy - fy, cx - fx)
                    head_len = 15.0
                    spread = math.pi / 6.0
                    for sign in (-1.0, 1.0):
                        wx = cx - head_len * math.cos(angle + sign * spread)
                        wy = cy - head_len * math.sin(angle + sign * spread)
                        painter.drawLine(QtCore.QPointF(cx, cy), QtCore.QPointF(wx, wy))

                    r = 12.0 + 6.0 * pulse
                    painter.setBrush(QtCore.Qt.BrushStyle.NoBrush)
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)
                    if item.label:
                        self._draw_badge(painter, item.label, fx, max(24.0, fy - 18.0), color)

                elif item.style == AnnotationStyle.RIPPLE:
                    r = 10.0 + 22.0 * pulse
                    ring = QtGui.QColor(color)
                    ring.setAlphaF(0.9 - 0.7 * pulse)
                    painter.setBrush(QtCore.Qt.BrushStyle.NoBrush)
                    painter.setPen(QtGui.QPen(ring, 3.0))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)
                    painter.setBrush(color)
                    painter.setPen(QtCore.Qt.PenStyle.NoPen)
                    painter.drawEllipse(QtCore.QPointF(cx, cy), 5.0, 5.0)

                elif item.style == AnnotationStyle.LABEL and item.label:
                    self._draw_badge(painter, item.label, cx, cy, color)

            painter.end()

        @staticmethod
        def _draw_badge(
            painter: QtGui.QPainter,
            text: str,
            cx: float,
            cy: float,
            accent: QtGui.QColor,
        ) -> None:
            font = QtGui.QFont("Segoe UI", 10, QtGui.QFont.Weight.DemiBold)
            painter.setFont(font)
            metrics = painter.fontMetrics()
            tw = metrics.horizontalAdvance(text) + 22
            th = metrics.height() + 10
            rect = QtCore.QRectF(cx - tw / 2.0, cy - th / 2.0, tw, th)
            painter.setBrush(QtGui.QColor(12, 14, 18, 220))
            painter.setPen(QtGui.QPen(accent, 1.5))
            painter.drawRoundedRect(rect, th / 2.0, th / 2.0)
            painter.setPen(QtGui.QColor("#FFFFFF"))
            painter.drawText(rect, QtCore.Qt.AlignmentFlag.AlignCenter, text)

    return AnnotationCanvasWindow


try:
    AnnotationCanvasWindow = _build_canvas_class()
except Exception:
    AnnotationCanvasWindow = None  # type: ignore[assignment,misc]
