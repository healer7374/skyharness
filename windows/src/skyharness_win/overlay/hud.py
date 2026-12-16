from __future__ import annotations

import math
from collections.abc import Callable

from ..core.i18n import AppLanguage, L10n, ResolvedLanguage
from ..core.models import LiveSessionState, OperatingMode, VoiceVisualPhase
from .canvas import exclude_hwnd_from_capture
from .theme import AURORA_GLASS


def _build_hud_class():  # type: ignore[no-untyped-def]
    from PySide6 import QtCore, QtGui, QtWidgets

    class AuroraWaveformWidget(QtWidgets.QWidget):
        """5-bar Aurora waveform driven by live RMS audio levels.
        Maintains ZERO running timers in Standby / Listening (updates only on real audio callbacks)."""

        BAR_WEIGHTS = (0.52, 0.84, 1.0, 0.82, 0.56)

        def __init__(self, parent: QtWidgets.QWidget | None = None) -> None:
            super().__init__(parent)
            self._phase = VoiceVisualPhase.STANDBY
            self._level = 0.0
            self._breath = 0.0
            self.setFixedSize(28, 22)

            self._breath_timer = QtCore.QTimer(self)
            self._breath_timer.setInterval(45)
            self._breath_timer.timeout.connect(self._tick_breath)

        def set_phase(self, phase: VoiceVisualPhase) -> None:
            if self._phase == phase:
                return
            self._phase = phase
            if phase in (VoiceVisualPhase.THINKING, VoiceVisualPhase.EXECUTING):
                if not self._breath_timer.isActive():
                    self._breath_timer.start()
            else:
                self._breath_timer.stop()
                if phase == VoiceVisualPhase.STANDBY:
                    self._level = 0.0
            self.update()

        def set_level(self, level: float) -> None:
            clamped = min(max(float(level), 0.0), 1.0)
            if abs(clamped - self._level) > 0.015:
                self._level = clamped
                self.update()

        def _tick_breath(self) -> None:
            self._breath = (self._breath + 0.16) % (2.0 * math.pi)
            self.update()

        def paintEvent(self, _event: QtGui.QPaintEvent) -> None:  # noqa: N802
            painter = QtGui.QPainter(self)
            painter.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing, True)
            bar_w = 3.2
            gap = 2.6
            total_w = 5 * bar_w + 4 * gap
            start_x = (self.width() - total_w) / 2.0
            max_h = float(self.height() - 2)
            min_h = 4.0

            color_top = QtGui.QColor(AURORA_GLASS.phase_color(self._phase))
            color_bot = QtGui.QColor(
                AURORA_GLASS.aurora_violet
                if self._phase in (VoiceVisualPhase.LISTENING, VoiceVisualPhase.THINKING)
                else AURORA_GLASS.phase_color(self._phase)
            )

            for i in range(5):
                if self._phase == VoiceVisualPhase.STANDBY:
                    h = min_h + (2.0 if i == 2 else 0.0)
                elif self._phase == VoiceVisualPhase.LISTENING:
                    h = min_h + (0.18 + self._level * 0.82) * self.BAR_WEIGHTS[i] * (max_h - min_h)
                elif self._phase == VoiceVisualPhase.THINKING:
                    wave = 0.5 + 0.5 * math.sin(self._breath + i * 0.7)
                    h = min_h + (0.28 + 0.55 * wave) * (max_h - min_h)
                else:
                    wave = 0.5 + 0.5 * math.sin(self._breath * 1.3 + i * 0.9)
                    h = min_h + (0.35 + 0.6 * wave) * (max_h - min_h)

                x = start_x + i * (bar_w + gap)
                y = (self.height() - h) / 2.0
                grad = QtGui.QLinearGradient(x, y, x, y + h)
                grad.setColorAt(0.0, color_top)
                grad.setColorAt(1.0, color_bot)
                painter.setBrush(QtGui.QBrush(grad))
                painter.setPen(QtCore.Qt.PenStyle.NoPen)
                painter.drawRoundedRect(QtCore.QRectF(x, y, bar_w, h), bar_w / 2.0, bar_w / 2.0)

            painter.end()

    class FloatingHUDWindow(QtWidgets.QWidget):
        """Dynamic Island-style Aurora Glass Floating Capsule HUD (`WDA_EXCLUDEFROMCAPTURE`)
        with 4 visual phases, live volume waveform, execution Stop button, and inline confirmation shelf."""

        def __init__(
            self,
            on_toggle_session: Callable[[], None] | None = None,
            on_toggle_mode: Callable[[], None] | None = None,
            on_emergency_stop: Callable[[], None] | None = None,
            on_confirm: Callable[[bool], None] | None = None,
        ) -> None:
            super().__init__()
            self._on_toggle_session = on_toggle_session
            self._on_toggle_mode = on_toggle_mode
            self._on_emergency_stop = on_emergency_stop
            self._on_confirm = on_confirm
            self._language = AppLanguage.SYSTEM.resolved()
            self._drag_offset: QtCore.QPoint | None = None

            self.setWindowFlags(
                QtCore.Qt.WindowType.FramelessWindowHint
                | QtCore.Qt.WindowType.WindowStaysOnTopHint
                | QtCore.Qt.WindowType.Tool
                | QtCore.Qt.WindowType.WindowDoesNotAcceptFocus
            )
            self.setAttribute(QtCore.Qt.WidgetAttribute.WA_TranslucentBackground, True)
            self.setAttribute(QtCore.Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
            self.setFixedWidth(540)

            outer = QtWidgets.QVBoxLayout(self)
            outer.setContentsMargins(6, 6, 6, 6)
            outer.setSpacing(7)

            # Main Capsule
            self._capsule = QtWidgets.QFrame(self)
            self._capsule.setObjectName("capsule")
            self._capsule.setStyleSheet(
                f"""
                QFrame#capsule {{
                    background-color: {AURORA_GLASS.hud_bg};
                    border: 1.2px solid rgba(56, 189, 248, 130);
                    border-top: 1.2px solid {AURORA_GLASS.border_top_highlight};
                    border-radius: 26px;
                }}
                QLabel {{ color: {AURORA_GLASS.text_primary}; font-family: "Segoe UI", "Microsoft YaHei UI", sans-serif; font-size: 12px; }}
                QPushButton {{
                    color: {AURORA_GLASS.text_primary};
                    background-color: rgba(255, 255, 255, 24);
                    border: 1px solid rgba(255, 255, 255, 32);
                    border-radius: 12px;
                    padding: 4px 10px;
                    font-weight: 600;
                    font-size: 11px;
                }}
                QPushButton:hover {{ background-color: rgba(255, 255, 255, 42); }}
                """
            )
            row = QtWidgets.QHBoxLayout(self._capsule)
            row.setContentsMargins(14, 8, 12, 8)
            row.setSpacing(9)

            self._waveform = AuroraWaveformWidget(self._capsule)
            row.addWidget(self._waveform)

            self._mode_btn = QtWidgets.QPushButton("Guide")
            self._mode_btn.clicked.connect(lambda: self._on_toggle_mode and self._on_toggle_mode())
            row.addWidget(self._mode_btn)

            self._subtitle = QtWidgets.QLabel(L10n.text("hud_ready", self._language))
            self._subtitle.setMinimumWidth(200)
            row.addWidget(self._subtitle, 1)

            self._live_btn = QtWidgets.QPushButton(L10n.text("hud_mic", self._language))
            self._live_btn.clicked.connect(lambda: self._on_toggle_session and self._on_toggle_session())
            row.addWidget(self._live_btn)

            self._stop_btn = QtWidgets.QPushButton(f"{L10n.text('hud_stop', self._language)}  Esc×2")
            self._stop_btn.setStyleSheet(
                f"background-color: {AURORA_GLASS.state_danger}; color: #FFFFFF; border: none; border-radius: 12px; padding: 4px 10px;"
            )
            self._stop_btn.clicked.connect(lambda: self._on_emergency_stop and self._on_emergency_stop())
            row.addWidget(self._stop_btn)
            outer.addWidget(self._capsule)

            # Inline Confirmation Shelf (hidden unless awaiting high-risk confirmation)
            self._confirm_shelf = QtWidgets.QFrame(self)
            self._confirm_shelf.setObjectName("confirmShelf")
            self._confirm_shelf.setStyleSheet(
                f"""
                QFrame#confirmShelf {{
                    background-color: rgba(18, 20, 30, 236);
                    border: 1.2px solid rgba(245, 158, 11, 165);
                    border-radius: 14px;
                }}
                QLabel {{ color: {AURORA_GLASS.text_primary}; font-size: 11.5px; }}
                """
            )
            c_row = QtWidgets.QHBoxLayout(self._confirm_shelf)
            c_row.setContentsMargins(14, 9, 12, 9)
            c_row.setSpacing(8)

            self._confirm_label = QtWidgets.QLabel("")
            c_row.addWidget(self._confirm_label, 1)

            self._confirm_btn = QtWidgets.QPushButton(L10n.text("hud_confirm", self._language))
            self._confirm_btn.setStyleSheet(
                f"background: qlineargradient(x1:0,y1:0,x2:1,y2:1, stop:0 {AURORA_GLASS.aurora_ice}, stop:1 {AURORA_GLASS.aurora_violet}); color: #060912; border-radius: 10px; padding: 4px 11px; font-weight: 700;"
            )
            self._confirm_btn.clicked.connect(lambda: self._on_confirm and self._on_confirm(True))
            c_row.addWidget(self._confirm_btn)

            self._deny_btn = QtWidgets.QPushButton(L10n.text("hud_cancel", self._language))
            self._deny_btn.setStyleSheet(
                "background-color: rgba(255,255,255,24); color: #F8FAFC; border-radius: 10px; padding: 4px 10px;"
            )
            self._deny_btn.clicked.connect(lambda: self._on_confirm and self._on_confirm(False))
            c_row.addWidget(self._deny_btn)

            self._confirm_shelf.hide()
            outer.addWidget(self._confirm_shelf)
            self.adjustSize()

        def show_top_center(self) -> None:
            screen = QtWidgets.QApplication.primaryScreen()
            if screen is not None:
                avail = screen.availableGeometry()
                x = avail.x() + (avail.width() - self.width()) // 2
                y = avail.y() + 14
                self.move(x, y)
            self.show()
            exclude_hwnd_from_capture(int(self.winId()))

        def set_language(self, language: ResolvedLanguage) -> None:
            self._language = language
            self._confirm_btn.setText(L10n.text("hud_confirm", language))
            self._deny_btn.setText(L10n.text("hud_cancel", language))
            self._stop_btn.setText(f"{L10n.text('hud_stop', language)}  Esc×2")

        def set_audio_level(self, level: float) -> None:
            self._waveform.set_level(level)

        def update_state(
            self,
            state: LiveSessionState,
            mode: OperatingMode,
            dry_run: bool,
            subtitle: str,
            awaiting_confirmation: bool = False,
        ) -> None:
            lang = self._language
            phase = state.visual_phase
            self._waveform.set_phase(phase)

            phase_key = f"phase_{phase.value}"
            mode_label = (
                L10n.text("mode_guide", lang)
                if mode == OperatingMode.GUIDE
                else (L10n.text("mode_act_dry", lang) if dry_run else L10n.text("mode_act", lang))
            )
            self._mode_btn.setText(f"{L10n.text(phase_key, lang)} · {mode_label}")
            self._subtitle.setText(subtitle)
            self._live_btn.setText(
                L10n.text("hud_mic", lang) if state == LiveSessionState.IDLE else L10n.text("hud_end", lang)
            )
            self._live_btn.setVisible(phase != VoiceVisualPhase.EXECUTING)

            self._confirm_shelf.setVisible(awaiting_confirmation)
            if awaiting_confirmation:
                self._confirm_label.setText(subtitle)
            self.adjustSize()

        def mousePressEvent(self, event: QtGui.QMouseEvent) -> None:  # noqa: N802
            if event.button() == QtCore.Qt.MouseButton.LeftButton:
                self._drag_offset = event.globalPosition().toPoint() - self.frameGeometry().topLeft()

        def mouseMoveEvent(self, event: QtGui.QMouseEvent) -> None:  # noqa: N802
            if self._drag_offset is not None:
                self.move(event.globalPosition().toPoint() - self._drag_offset)

        def mouseReleaseEvent(self, _event: QtGui.QMouseEvent) -> None:  # noqa: N802
            self._drag_offset = None

    return FloatingHUDWindow


try:
    FloatingHUDWindow = _build_hud_class()
except Exception:
    FloatingHUDWindow = None  # type: ignore[assignment,misc]
