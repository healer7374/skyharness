from __future__ import annotations

import asyncio
import sys
import threading
from datetime import datetime
from pathlib import Path

from ..core.config import ProviderKind
from ..core.geometry import NormalizedPoint, NormalizedRect
from ..core.models import AnnotationItem, AnnotationStyle, AudioMonitoringMode, OperatingMode, VoiceTriggerMode
from ..core.safety import HighRiskCategory
from ..trace.recorder import TraceLoader, TraceRecorder
from ..vision.capture import enable_per_monitor_dpi_awareness
from .orchestrator import SkyWindowsOrchestrator, UIEventCallbacks


def main() -> None:
    enable_per_monitor_dpi_awareness()
    try:
        from PySide6 import QtCore, QtGui, QtWidgets
    except ImportError:
        print(
            "PySide6 is required for the desktop UI. Install with: uv sync --extra desktop --extra windows",
            file=sys.stderr,
        )
        raise SystemExit(1)

    from ..overlay.canvas import AnnotationCanvasWindow
    from ..overlay.hud import FloatingHUDWindow

    class SignalBridge(QtCore.QObject):
        log_signal = QtCore.Signal(str)
        hud_signal = QtCore.Signal(object, object, bool, str, bool)
        show_annotation_signal = QtCore.Signal(object)
        clear_annotations_signal = QtCore.Signal()
        capture_summary_signal = QtCore.Signal(str)
        uia_summary_signal = QtCore.Signal(str)
        traces_changed_signal = QtCore.Signal()
        overlay_geometry_signal = QtCore.Signal(object)

    app = QtWidgets.QApplication(sys.argv)
    app.setApplicationName("SkyHarness for Windows")

    loop = asyncio.new_event_loop()
    loop_thread = threading.Thread(target=loop.run_forever, daemon=True)
    loop_thread.start()

    bridge = SignalBridge()
    callbacks = UIEventCallbacks(
        on_log=bridge.log_signal.emit,
        on_hud_update=bridge.hud_signal.emit,
        on_show_annotation=bridge.show_annotation_signal.emit,
        on_clear_annotations=bridge.clear_annotations_signal.emit,
        on_capture_summary=bridge.capture_summary_signal.emit,
        on_uia_summary=bridge.uia_summary_signal.emit,
        on_traces_changed=bridge.traces_changed_signal.emit,
        on_overlay_geometry=bridge.overlay_geometry_signal.emit,
    )
    orch = SkyWindowsOrchestrator(loop=loop, callbacks=callbacks)

    canvas = AnnotationCanvasWindow()
    hud = FloatingHUDWindow(
        on_toggle_session=lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop),
        on_toggle_mode=orch.toggle_mode,
        on_emergency_stop=lambda: asyncio.run_coroutine_threadsafe(orch.trigger_emergency_stop("HUD button"), loop),
        on_confirm=lambda approved: loop.call_soon_threadsafe(orch.resolve_confirmation, approved),
    )

    bridge.show_annotation_signal.connect(canvas.show_annotation)
    bridge.clear_annotations_signal.connect(canvas.clear_all)
    bridge.hud_signal.connect(hud.update_state)
    bridge.overlay_geometry_signal.connect(canvas.attach_to_geometry)

    # Main Control Center Window
    window = QtWidgets.QMainWindow()
    window.setWindowTitle("SkyHarness for Windows — Control Center")
    window.resize(840, 620)

    tabs = QtWidgets.QTabWidget()
    window.setCentralWidget(tabs)

    # --- Tab 1: Live & Control ---
    tab1 = QtWidgets.QWidget()
    t1_layout = QtWidgets.QVBoxLayout(tab1)

    header = QtWidgets.QHBoxLayout()
    title_lbl = QtWidgets.QLabel("<b>SkyHarness Windows</b> — Ctrl+Space: Live • Right Alt: PTT • Double-Esc: Stop")
    header.addWidget(title_lbl, 1)

    mode_combo = QtWidgets.QComboBox()
    mode_combo.addItems(["Guide (Visual Only)", "Act (Execute)"])
    mode_combo.setCurrentIndex(0 if orch.config.operating_mode == OperatingMode.GUIDE else 1)
    mode_combo.currentIndexChanged.connect(
        lambda idx: (
            setattr(orch.config, "operating_mode", OperatingMode.GUIDE if idx == 0 else OperatingMode.ACT),
            orch.save_config(),
        )
    )
    header.addWidget(mode_combo)

    trig_combo = QtWidgets.QComboBox()
    trig_combo.addItems(["Toggle Session", "Push-to-Talk"])
    trig_combo.setCurrentIndex(0 if orch.config.voice_trigger_mode == VoiceTriggerMode.TOGGLE_SESSION else 1)
    trig_combo.currentIndexChanged.connect(
        lambda idx: (
            setattr(
                orch.config,
                "voice_trigger_mode",
                VoiceTriggerMode.TOGGLE_SESSION if idx == 0 else VoiceTriggerMode.PUSH_TO_TALK,
            ),
            orch.save_config(),
        )
    )
    header.addWidget(trig_combo)

    audio_combo = QtWidgets.QComboBox()
    audio_combo.addItems(["Speaker (Echo Gate)", "Headset (Full Duplex)"])
    audio_combo.setCurrentIndex(0 if orch.config.audio_monitoring_mode == AudioMonitoringMode.SPEAKER else 1)
    audio_combo.currentIndexChanged.connect(
        lambda idx: orch.set_audio_monitoring_mode(
            AudioMonitoringMode.SPEAKER if idx == 0 else AudioMonitoringMode.HEADSET
        )
    )
    header.addWidget(audio_combo)

    dry_check = QtWidgets.QCheckBox("Dry-Run")
    dry_check.setChecked(orch.config.dry_run)
    dry_check.toggled.connect(lambda v: (setattr(orch.config, "dry_run", v), orch.save_config()))
    header.addWidget(dry_check)

    live_btn = QtWidgets.QPushButton("Start / Stop Live")
    live_btn.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop))
    header.addWidget(live_btn)

    hud_btn = QtWidgets.QPushButton("Show HUD")
    hud_btn.clicked.connect(lambda: hud.hide() if hud.isVisible() else hud.show_top_center())
    header.addWidget(hud_btn)
    t1_layout.addLayout(header)

    # Worker dispatch bar
    worker_row = QtWidgets.QHBoxLayout()
    goal_input = QtWidgets.QLineEdit()
    goal_input.setPlaceholderText("Enter a multi-step desktop goal to test the async background Worker...")
    worker_row.addWidget(goal_input, 1)
    dispatch_btn = QtWidgets.QPushButton("Dispatch Worker")

    def _dispatch_goal() -> None:
        goal = goal_input.text().strip()
        if goal:
            goal_input.clear()
            asyncio.run_coroutine_threadsafe(orch.start_worker_task(goal), loop)

    dispatch_btn.clicked.connect(_dispatch_goal)
    worker_row.addWidget(dispatch_btn)
    t1_layout.addLayout(worker_row)

    # Diagnostics
    diag_row = QtWidgets.QHBoxLayout()
    btn_overlay = QtWidgets.QPushButton("1. Overlay Highlight Demo")
    btn_overlay.clicked.connect(
        lambda: (
            canvas.show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(360, 260, 280, 140),
                    style=AnnotationStyle.HIGHLIGHT,
                    label="SkyHarness Win32 Click-Through Highlight",
                    ttl_seconds=4.5,
                )
            ),
            canvas.show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(480, 310, 40, 40),
                    style=AnnotationStyle.ARROW,
                    label="Guide Pointer",
                    color_hex="#34D399",
                    from_point=NormalizedPoint(240, 180),
                    ttl_seconds=4.5,
                )
            ),
        )
    )
    diag_row.addWidget(btn_overlay)

    btn_capture = QtWidgets.QPushButton("2. Privacy Screen Capture")
    btn_capture.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_screen_capture_demo(), loop))
    diag_row.addWidget(btn_capture)

    btn_uia = QtWidgets.QPushButton("3. Inspect UIA Tree")
    btn_uia.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_uia_demo(), loop))
    diag_row.addWidget(btn_uia)

    btn_gate = QtWidgets.QPushButton("4. High-Risk Gate Demo")
    btn_gate.clicked.connect(
        lambda: (
            hud.show_top_center(),
            asyncio.run_coroutine_threadsafe(
                orch.request_user_confirmation(
                    'Click "Send Email"',
                    "Action appears to send a message or email.",
                    HighRiskCategory.MESSAGING,
                    NormalizedPoint(780, 820),
                ),
                loop,
            ),
        )
    )
    diag_row.addWidget(btn_gate)
    t1_layout.addLayout(diag_row)

    cap_label = QtWidgets.QLabel("Last Capture: Not captured yet")
    uia_label = QtWidgets.QLabel("Last UIA Tree: Not inspected yet")
    bridge.capture_summary_signal.connect(lambda s: cap_label.setText(f"Last Capture: {s}"))
    bridge.uia_summary_signal.connect(lambda s: uia_label.setText(f"Last UIA Tree: {s}"))
    t1_layout.addWidget(cap_label)
    t1_layout.addWidget(uia_label)

    log_view = QtWidgets.QPlainTextEdit()
    log_view.setReadOnly(True)
    bridge.log_signal.connect(lambda msg: log_view.appendPlainText(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}"))
    t1_layout.addWidget(log_view, 1)
    tabs.addTab(tab1, "Live & Control")

    # --- Tab 2: Models & Keys ---
    tab2 = QtWidgets.QWidget()
    form = QtWidgets.QFormLayout(tab2)

    live_model_edit = QtWidgets.QLineEdit(orch.config.live_provider.model)
    live_model_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "model", v.strip()), orch.save_config()))
    form.addRow("Gemini Live Model:", live_model_edit)

    live_url_edit = QtWidgets.QLineEdit(orch.config.live_provider.base_url or "")
    live_url_edit.setPlaceholderText("Optional custom Base URL")
    live_url_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "base_url", v.strip() or None), orch.save_config()))
    form.addRow("Gemini Live Base URL:", live_url_edit)

    worker_provider_combo = QtWidgets.QComboBox()
    for i, p in enumerate(ProviderKind):
        worker_provider_combo.addItem(p.display_name, p)
        if p == orch.config.worker_provider.kind:
            worker_provider_combo.setCurrentIndex(i)
    worker_model_edit = QtWidgets.QLineEdit(orch.config.worker_provider.model)
    worker_url_edit = QtWidgets.QLineEdit(orch.config.worker_provider.base_url or "")
    worker_url_edit.setPlaceholderText("Optional custom Base URL (OpenRouter / Ollama / Gateway)")

    def _on_worker_provider(idx: int) -> None:
        kind: ProviderKind = worker_provider_combo.itemData(idx)
        orch.config.worker_provider.kind = kind
        defaults = {
            ProviderKind.GEMINI: "gemini-4-hydrogen",
            ProviderKind.ANTHROPIC: "claude-sonnet-4-20250514",
            ProviderKind.OPENAI_COMPATIBLE: "gpt-4.1",
        }
        worker_model_edit.setText(defaults[kind])
        orch.save_config()

    worker_provider_combo.currentIndexChanged.connect(_on_worker_provider)
    worker_model_edit.textChanged.connect(lambda v: (setattr(orch.config.worker_provider, "model", v.strip()), orch.save_config()))
    worker_url_edit.textChanged.connect(lambda v: (setattr(orch.config.worker_provider, "base_url", v.strip() or None), orch.save_config()))
    form.addRow("Worker Provider:", worker_provider_combo)
    form.addRow("Worker Model ID:", worker_model_edit)
    form.addRow("Worker Base URL:", worker_url_edit)

    diff_spin = QtWidgets.QSpinBox()
    diff_spin.setRange(1, 30)
    diff_spin.setValue(int(orch.config.frame_diff_threshold))
    diff_spin.valueChanged.connect(lambda v: (setattr(orch.config, "frame_diff_threshold", float(v)), orch.save_config()))
    form.addRow("Frame Diff Threshold (MAD):", diff_spin)

    heartbeat_spin = QtWidgets.QSpinBox()
    heartbeat_spin.setRange(2, 15)
    heartbeat_spin.setSuffix(" s")
    heartbeat_spin.setValue(int(orch.config.idle_heartbeat_seconds))
    heartbeat_spin.valueChanged.connect(lambda v: (setattr(orch.config, "idle_heartbeat_seconds", float(v)), orch.save_config()))
    form.addRow("Static Idle Heartbeat:", heartbeat_spin)

    reset_btn = QtWidgets.QPushButton("Reset All Settings to Defaults")
    reset_btn.clicked.connect(orch.reset_config)
    form.addRow("", reset_btn)

    for provider in ProviderKind:
        row = QtWidgets.QHBoxLayout()
        inp = QtWidgets.QLineEdit()
        inp.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        configured = orch.credentials.api_key(provider) is not None
        inp.setPlaceholderText("Configured (Credential Manager / Env)" if configured else f"Paste {provider.env_var}...")
        save_btn = QtWidgets.QPushButton("Save")
        save_btn.clicked.connect(lambda _=False, p=provider, e=inp: (orch.save_api_key(p, e.text()), e.clear()))
        row.addWidget(inp, 1)
        row.addWidget(save_btn)
        form.addRow(f"{provider.display_name} Key:", row)

    tabs.addTab(tab2, "Models & Keys")

    # --- Tab 3: Trace Inspector ---
    tab3 = QtWidgets.QWidget()
    t3_layout = QtWidgets.QHBoxLayout(tab3)
    session_list = QtWidgets.QListWidget()
    event_list = QtWidgets.QListWidget()
    preview_label = QtWidgets.QLabel("Select an event with a snapshot to preview")
    preview_label.setAlignment(QtCore.Qt.AlignmentFlag.AlignCenter)

    right_col = QtWidgets.QVBoxLayout()
    right_col.addWidget(event_list, 2)
    right_col.addWidget(preview_label, 1)
    t3_layout.addWidget(session_list, 1)
    t3_layout.addLayout(right_col, 2)

    current_session_dir: list[Path | None] = [None]
    loaded_events: list[object] = []

    def _reload_sessions() -> None:
        session_list.clear()
        for s in TraceLoader.list_sessions(TraceRecorder.default_base_directory()):
            item = QtWidgets.QListWidgetItem(f"{s.session_id} ({s.event_count})")
            item.setData(QtCore.Qt.ItemDataRole.UserRole, s.directory)
            session_list.addItem(item)

    def _on_select_session(item: QtWidgets.QListWidgetItem) -> None:
        sdir: Path = item.data(QtCore.Qt.ItemDataRole.UserRole)
        current_session_dir[0] = sdir
        event_list.clear()
        loaded_events.clear()
        for ev in TraceLoader.load_events(sdir):
            loaded_events.append(ev)
            lat = f" [{ev.latency_ms}ms]" if ev.latency_ms is not None else ""
            event_list.addItem(f"[{ev.kind}]{lat} {ev.summary}")

    def _on_select_event(row: int) -> None:
        if row < 0 or row >= len(loaded_events) or current_session_dir[0] is None:
            return
        ev = loaded_events[row]
        snap = getattr(ev, "snapshot_file_name", None)
        if not snap:
            preview_label.setText("No snapshot attached to this event.")
            return
        path = current_session_dir[0] / snap
        if path.suffix.lower() == ".jpg" and path.exists():
            pix = QtGui.QPixmap(str(path)).scaledToHeight(200, QtCore.Qt.TransformationMode.SmoothTransformation)
            preview_label.setPixmap(pix)
        elif path.exists():
            preview_label.setText(path.read_text(encoding="utf-8")[:1200])

    session_list.itemClicked.connect(_on_select_session)
    event_list.currentRowChanged.connect(_on_select_event)
    bridge.traces_changed_signal.connect(_reload_sessions)
    _reload_sessions()
    tabs.addTab(tab3, "Trace Inspector")

    # System Tray Icon
    tray = QtWidgets.QSystemTrayIcon(app.style().standardIcon(QtWidgets.QStyle.StandardPixmap.SP_ComputerIcon), app)
    tray_menu = QtWidgets.QMenu()
    tray_menu.addAction("Open Control Center", window.showNormal)
    tray_menu.addAction("Start / Stop Live (Ctrl+Space)", lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop))
    tray_menu.addAction("Emergency Stop (Double-Esc)", lambda: asyncio.run_coroutine_threadsafe(orch.trigger_emergency_stop("System Tray"), loop))
    tray_menu.addSeparator()
    tray_menu.addAction("Quit", app.quit)
    tray.setContextMenu(tray_menu)
    tray.show()

    orch.start_monitors()
    window.show()
    exit_code = app.exec()
    orch.stop_monitors()
    loop.call_soon_threadsafe(loop.stop)
    raise SystemExit(exit_code)


if __name__ == "__main__":
    main()
