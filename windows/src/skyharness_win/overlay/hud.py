from __future__ import annotations

from collections.abc import Callable

from ..core.i18n import AppLanguage, L10n, ResolvedLanguage
from ..core.models import LiveSessionState, OperatingMode
from .canvas import exclude_hwnd_from_capture


def _build_hud_class():  # type: ignore[no-untyped-def]
    from PySide6 import QtCore, QtGui, QtWidgets

    class FloatingHUDWindow(QtWidgets.QWidget):
        """Frameless, non-activating Floating Capsule HUD anchored near top-center of the screen
        and hidden from screen capture via `WDA_EXCLUDEFROMCAPTURE`."""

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
            self.setFixedSize(490, 60)

            container = QtWidgets.QFrame(self)
            container.setObjectName("capsule")
            container.setStyleSheet(
                """
                QFrame#capsule {
                    background-color: rgba(14, 16, 22, 226);
                    border: 1.5px solid rgba(56, 189, 248, 165);
                    border-radius: 26px;
                }
                QLabel { color: #FFFFFF; font-family: "Segoe UI", sans-serif; font-size: 12px; }
                QPushButton {
                    color: #FFFFFF;
                    background-color: rgba(255, 255, 255, 28);
                    border: none;
                    border-radius: 12px;
                    padding: 4px 10px;
                    font-weight: 600;
                    font-size: 11px;
                }
                QPushButton:hover { background-color: rgba(255, 255, 255, 48); }
                """
            )
            outer = QtWidgets.QVBoxLayout(self)
            outer.setContentsMargins(4, 4, 4, 4)
            outer.addWidget(container)

            row = QtWidgets.QHBoxLayout(container)
            row.setContentsMargins(14, 6, 12, 6)
            row.setSpacing(8)

            self._dot = QtWidgets.QLabel("●")
            self._dot.setStyleSheet("color: #9CA3AF; font-size: 14px;")
            row.addWidget(self._dot)

            self._mode_btn = QtWidgets.QPushButton("Guide")
            self._mode_btn.clicked.connect(lambda: self._on_toggle_mode and self._on_toggle_mode())
            row.addWidget(self._mode_btn)

            self._subtitle = QtWidgets.QLabel("Ready — press Ctrl+Space to start")
            self._subtitle.setMinimumWidth(200)
            row.addWidget(self._subtitle, 1)

            self._confirm_btn = QtWidgets.QPushButton("Confirm")
            self._confirm_btn.setStyleSheet("background-color: #2563EB; color: white;")
            self._confirm_btn.clicked.connect(lambda: self._on_confirm and self._on_confirm(True))
            self._confirm_btn.hide()
            row.addWidget(self._confirm_btn)

            self._deny_btn = QtWidgets.QPushButton("Cancel")
            self._deny_btn.clicked.connect(lambda: self._on_confirm and self._on_confirm(False))
            self._deny_btn.hide()
            row.addWidget(self._deny_btn)

            self._live_btn = QtWidgets.QPushButton("Mic")
            self._live_btn.clicked.connect(lambda: self._on_toggle_session and self._on_toggle_session())
            row.addWidget(self._live_btn)

            self._stop_btn = QtWidgets.QPushButton("Stop")
            self._stop_btn.setStyleSheet("background-color: rgba(220, 38, 38, 190); color: white;")
            self._stop_btn.clicked.connect(lambda: self._on_emergency_stop and self._on_emergency_stop())
            row.addWidget(self._stop_btn)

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
            self._stop_btn.setText(L10n.text("hud_stop", language))

        def update_state(
            self,
            state: LiveSessionState,
            mode: OperatingMode,
            dry_run: bool,
            subtitle: str,
            awaiting_confirmation: bool = False,
        ) -> None:
            colors = {
                LiveSessionState.IDLE: "#9CA3AF",
                LiveSessionState.CONNECTING: "#FACC15",
                LiveSessionState.RECONNECTING: "#FACC15",
                LiveSessionState.LISTENING: "#38BDF8",
                LiveSessionState.SPEAKING: "#34D399",
                LiveSessionState.EXECUTING_FAST_ACTION: "#FB923C",
                LiveSessionState.RUNNING_WORKER_TASK: "#FB923C",
                LiveSessionState.AWAITING_CONFIRMATION: "#F59E0B",
                LiveSessionState.PAUSED_BY_TAKEOVER: "#EF4444",
                LiveSessionState.EMERGENCY_STOPPED: "#EF4444",
            }
            lang = self._language
            self._dot.setStyleSheet(f"color: {colors.get(state, '#9CA3AF')}; font-size: 14px;")
            mode_label = (
                L10n.text("mode_guide", lang)
                if mode == OperatingMode.GUIDE
                else (L10n.text("mode_act_dry", lang) if dry_run else L10n.text("mode_act", lang))
            )
            self._mode_btn.setText(mode_label)
            self._subtitle.setText(subtitle)
            self._live_btn.setText(L10n.text("hud_mic", lang) if state == LiveSessionState.IDLE else L10n.text("hud_end", lang))
            self._confirm_btn.setText(L10n.text("hud_confirm", lang))
            self._deny_btn.setText(L10n.text("hud_cancel", lang))
            self._stop_btn.setText(L10n.text("hud_stop", lang))

            self._confirm_btn.setVisible(awaiting_confirmation)
            self._deny_btn.setVisible(awaiting_confirmation)
            self._live_btn.setVisible(not awaiting_confirmation)
            self._stop_btn.setVisible(not awaiting_confirmation)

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
