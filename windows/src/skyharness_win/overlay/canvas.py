from __future__ import annotations

import ctypes
import math
import sys

from ..core.geometry import CoordinateMapper
from ..core.models import AnnotationItem, AnnotationStyle
from .theme import AURORA_GLASS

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
        """Full-screen transparent click-through Aurora overlay rendering high-contrast
        dual-stroke focus boxes, floating rounded monospace numeric badges (`01`, `02`),
        smooth guide arrows, and click ripples readable on both light and dark wallpapers."""

        def __init__(self) -> None:
            super().__init__()
            self._items: dict[str, AnnotationItem] = {}
            self._timers: dict[str, QtCore.QTimer] = {}
            self._next_badge: int = 1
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

            # Only ticks while active annotations exist -> zero idle CPU usage!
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

            if item.badge_number is None and item.style != AnnotationStyle.RIPPLE:
                item.badge_number = self._next_badge
                self._next_badge += 1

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
                self._next_badge = 1
            self.update()

        def clear_all(self) -> None:
            for timer in self._timers.values():
                timer.stop()
            self._timers.clear()
            self._items.clear()
            self._anim_timer.stop()
            self._next_badge = 1
            self.update()

        def _tick_animation(self) -> None:
            self._pulse_phase = (self._pulse_phase + 0.12) % (2.0 * math.pi)
            self.update()

        def paintEvent(self, _event: QtGui.QPaintEvent) -> None:  # noqa: N802
            if not self._items:
                return
            painter = QtGui.QPainter(self)
            painter.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing, True)
            w, h = float(self.width()), float(self.height())
            pulse = 0.5 + 0.5 * math.sin(self._pulse_phase)
            violet = QtGui.QColor(AURORA_GLASS.aurora_violet)

            for item in self._items.values():
                color = QtGui.QColor(item.color_hex)
                if not color.isValid():
                    color = QtGui.QColor(AURORA_GLASS.aurora_ice)

                vx, vy, vw, vh = CoordinateMapper.normalized_rect_to_widget_rect(item.rect, w, h)
                vw = max(vw, 30.0)
                vh = max(vh, 30.0)
                cx, cy = vx + vw / 2.0, vy + vh / 2.0
                badge_str = f"{item.badge_number:02d}" if item.badge_number is not None else None

                if item.style == AnnotationStyle.HIGHLIGHT:
                    rect = QtCore.QRectF(vx, vy, vw, vh)
                    # Soft outer bloom + dark contrast backing for light wallpapers
                    glow = QtGui.QColor(color)
                    glow.setAlphaF(0.14 + 0.10 * pulse)
                    painter.setBrush(QtCore.Qt.BrushStyle.NoBrush)
                    painter.setPen(QtGui.QPen(glow, 8.5))
                    painter.drawRoundedRect(rect, 12.0, 12.0)

                    painter.setPen(QtGui.QPen(QtGui.QColor(0, 0, 0, 175), 5.0))
                    painter.drawRoundedRect(rect, 12.0, 12.0)

                    fill = QtGui.QColor(color)
                    fill.setAlphaF(0.06 + 0.07 * pulse)
                    grad = QtGui.QLinearGradient(rect.topLeft(), rect.bottomRight())
                    grad.setColorAt(0.0, color)
                    grad.setColorAt(0.5, violet)
                    grad.setColorAt(1.0, color)
                    painter.setBrush(fill)
                    painter.setPen(QtGui.QPen(QtGui.QBrush(grad), 2.3))
                    painter.drawRoundedRect(rect, 12.0, 12.0)

                    self._draw_floating_tag(painter, badge_str, item.label, max(80.0, vx + 64.0), max(24.0, vy - 20.0), color)

                elif item.style == AnnotationStyle.ARROW:
                    origin = item.from_point or item.rect.center
                    fx, fy = CoordinateMapper.normalized_point_to_widget_point(origin, w, h)
                    painter.setPen(QtGui.QPen(QtGui.QColor(0, 0, 0, 165), 6.0, QtCore.Qt.PenStyle.SolidLine, QtCore.Qt.PenCapStyle.RoundCap))
                    painter.drawLine(QtCore.QPointF(fx, fy), QtCore.QPointF(cx, cy))

                    grad = QtGui.QLinearGradient(QtCore.QPointF(fx, fy), QtCore.QPointF(cx, cy))
                    grad.setColorAt(0.0, violet)
                    grad.setColorAt(1.0, color)
                    painter.setPen(QtGui.QPen(QtGui.QBrush(grad), 2.8, QtCore.Qt.PenStyle.SolidLine, QtCore.Qt.PenCapStyle.RoundCap))
                    painter.drawLine(QtCore.QPointF(fx, fy), QtCore.QPointF(cx, cy))

                    angle = math.atan2(cy - fy, cx - fx)
                    head_len = 14.0
                    spread = math.pi / 6.0
                    for sign in (-1.0, 1.0):
                        wx = cx - head_len * math.cos(angle + sign * spread)
                        wy = cy - head_len * math.sin(angle + sign * spread)
                        painter.drawLine(QtCore.QPointF(cx, cy), QtCore.QPointF(wx, wy))

                    r = 12.0 + 5.0 * pulse
                    painter.setBrush(QtCore.Qt.BrushStyle.NoBrush)
                    painter.setPen(QtGui.QPen(QtGui.QColor(0, 0, 0, 165), 4.8))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)
                    painter.setPen(QtGui.QPen(color, 2.4))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)

                    self._draw_floating_tag(painter, badge_str, item.label, max(80.0, fx), max(24.0, fy - 20.0), color)

                elif item.style == AnnotationStyle.RIPPLE:
                    r = 10.0 + 20.0 * pulse
                    painter.setBrush(QtCore.Qt.BrushStyle.NoBrush)
                    painter.setPen(QtGui.QPen(QtGui.QColor(0, 0, 0, 120), 4.5))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)
                    ring = QtGui.QColor(color)
                    ring.setAlphaF(0.92 - 0.65 * pulse)
                    painter.setPen(QtGui.QPen(ring, 2.5))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), r, r)
                    painter.setBrush(QtGui.QColor("#FFFFFF"))
                    painter.setPen(QtGui.QPen(color, 2.0))
                    painter.drawEllipse(QtCore.QPointF(cx, cy), 4.0, 4.0)

                elif item.style == AnnotationStyle.LABEL:
                    self._draw_floating_tag(painter, badge_str, item.label or "Guide", cx, cy, color)

            painter.end()

        @staticmethod
        def _draw_floating_tag(
            painter: QtGui.QPainter,
            badge_str: str | None,
            text: str | None,
            cx: float,
            cy: float,
            accent: QtGui.QColor,
        ) -> None:
            if not badge_str and not text:
                return
            mono_font = QtGui.QFont("Cascadia Mono", 9, QtGui.QFont.Weight.Bold)
            ui_font = QtGui.QFont("Segoe UI", 9, QtGui.QFont.Weight.DemiBold)

            badge_w = 0
            if badge_str:
                painter.setFont(mono_font)
                badge_w = painter.fontMetrics().horizontalAdvance(badge_str) + 12

            text_w = 0
            if text:
                painter.setFont(ui_font)
                text_w = painter.fontMetrics().horizontalAdvance(text)

            gap = 6 if (badge_str and text) else 0
            pad_x = 8
            total_w = float(pad_x * 2 + badge_w + gap + text_w)
            total_h = 26.0
            pill = QtCore.QRectF(cx - total_w / 2.0, cy - total_h / 2.0, total_w, total_h)

            painter.setBrush(QtGui.QColor(11, 15, 26, 236))
            painter.setPen(QtGui.QPen(accent, 1.3))
            painter.drawRoundedRect(pill, 9.0, 9.0)

            cursor_x = pill.left() + pad_x
            if badge_str:
                badge_rect = QtCore.QRectF(cursor_x, pill.top() + 4.0, float(badge_w), total_h - 8.0)
                painter.setBrush(accent)
                painter.setPen(QtCore.Qt.PenStyle.NoPen)
                painter.drawRoundedRect(badge_rect, 5.0, 5.0)
                painter.setFont(mono_font)
                painter.setPen(QtGui.QColor("#090D16"))
                painter.drawText(badge_rect, QtCore.Qt.AlignmentFlag.AlignCenter, badge_str)
                cursor_x += badge_w + gap

            if text:
                text_rect = QtCore.QRectF(cursor_x, pill.top(), float(text_w + 4), total_h)
                painter.setFont(ui_font)
                painter.setPen(QtGui.QColor("#F8FAFC"))
                painter.drawText(text_rect, QtCore.Qt.AlignmentFlag.AlignVCenter | QtCore.Qt.AlignmentFlag.AlignLeft, text)

    return AnnotationCanvasWindow


try:
    AnnotationCanvasWindow = _build_canvas_class()
except Exception:
    AnnotationCanvasWindow = None  # type: ignore[assignment,misc]
