from __future__ import annotations

import asyncio
import sys
import threading
from datetime import datetime
from pathlib import Path

from ..core.config import ProviderKind
from ..core.geometry import NormalizedPoint, NormalizedRect
from ..core.i18n import AppLanguage, VoiceLanguagePreference
from ..core.models import (
    AnnotationItem,
    AnnotationStyle,
    AudioMonitoringMode,
    LiveSessionState,
    OperatingMode,
    VoiceTriggerMode,
)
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
    hud.set_language(orch.resolved_language)

    bridge.show_annotation_signal.connect(canvas.show_annotation)
    bridge.clear_annotations_signal.connect(canvas.clear_all)
    bridge.hud_signal.connect(hud.update_state)
    bridge.overlay_geometry_signal.connect(canvas.attach_to_geometry)

    window = QtWidgets.QMainWindow()
    window.resize(880, 640)

    tabs = QtWidgets.QTabWidget()
    window.setCentralWidget(tabs)

    # --- Tab 1: Live & Control ---
    tab1 = QtWidgets.QWidget()
    t1_layout = QtWidgets.QVBoxLayout(tab1)

    header_top = QtWidgets.QHBoxLayout()
    title_lbl = QtWidgets.QLabel()
    header_top.addWidget(title_lbl, 1)

    header_lang_combo = QtWidgets.QComboBox()
    for lang in AppLanguage:
        header_lang_combo.addItem("", lang)
    header_top.addWidget(header_lang_combo)

    live_btn = QtWidgets.QPushButton()
    live_btn.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop))
    header_top.addWidget(live_btn)

    hud_btn = QtWidgets.QPushButton()
    hud_btn.clicked.connect(lambda: hud.hide() if hud.isVisible() else hud.show_top_center())
    header_top.addWidget(hud_btn)
    t1_layout.addLayout(header_top)

    header_controls = QtWidgets.QHBoxLayout()
    mode_combo = QtWidgets.QComboBox()
    mode_combo.addItems(["", ""])
    mode_combo.setCurrentIndex(0 if orch.config.operating_mode == OperatingMode.GUIDE else 1)
    mode_combo.currentIndexChanged.connect(
        lambda idx: (
            setattr(orch.config, "operating_mode", OperatingMode.GUIDE if idx == 0 else OperatingMode.ACT),
            orch.save_config(),
        )
    )
    header_controls.addWidget(mode_combo)

    trig_combo = QtWidgets.QComboBox()
    trig_combo.addItems(["", ""])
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
    header_controls.addWidget(trig_combo)

    audio_combo = QtWidgets.QComboBox()
    audio_combo.addItems(["", ""])
    audio_combo.setCurrentIndex(0 if orch.config.audio_monitoring_mode == AudioMonitoringMode.SPEAKER else 1)
    audio_combo.currentIndexChanged.connect(
        lambda idx: orch.set_audio_monitoring_mode(
            AudioMonitoringMode.SPEAKER if idx == 0 else AudioMonitoringMode.HEADSET
        )
    )
    header_controls.addWidget(audio_combo)

    dry_check = QtWidgets.QCheckBox()
    dry_check.setChecked(orch.config.dry_run)
    dry_check.toggled.connect(lambda v: (setattr(orch.config, "dry_run", v), orch.save_config()))
    header_controls.addWidget(dry_check)
    header_controls.addStretch(1)
    t1_layout.addLayout(header_controls)

    # Worker dispatch bar
    worker_row = QtWidgets.QHBoxLayout()
    goal_input = QtWidgets.QLineEdit()
    worker_row.addWidget(goal_input, 1)
    dispatch_btn = QtWidgets.QPushButton()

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
    btn_overlay = QtWidgets.QPushButton()
    btn_overlay.clicked.connect(
        lambda: (
            canvas.show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(360, 260, 280, 140),
                    style=AnnotationStyle.HIGHLIGHT,
                    label=orch.t("diag_overlay_label"),
                    ttl_seconds=4.5,
                )
            ),
            canvas.show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(480, 310, 40, 40),
                    style=AnnotationStyle.ARROW,
                    label=orch.t("diag_arrow_label"),
                    color_hex="#34D399",
                    from_point=NormalizedPoint(240, 180),
                    ttl_seconds=4.5,
                )
            ),
        )
    )
    diag_row.addWidget(btn_overlay)

    btn_capture = QtWidgets.QPushButton()
    btn_capture.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_screen_capture_demo(), loop))
    diag_row.addWidget(btn_capture)

    btn_uia = QtWidgets.QPushButton()
    btn_uia.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_uia_demo(), loop))
    diag_row.addWidget(btn_uia)

    btn_gate = QtWidgets.QPushButton()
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

    cap_label = QtWidgets.QLabel()
    uia_label = QtWidgets.QLabel()
    has_cap = [False]
    has_uia = [False]

    def _on_cap(s: str) -> None:
        has_cap[0] = True
        cap_label.setText(s)

    def _on_uia(s: str) -> None:
        has_uia[0] = True
        uia_label.setText(s)

    bridge.capture_summary_signal.connect(_on_cap)
    bridge.uia_summary_signal.connect(_on_uia)
    t1_layout.addWidget(cap_label)
    t1_layout.addWidget(uia_label)

    log_view = QtWidgets.QPlainTextEdit()
    log_view.setReadOnly(True)
    bridge.log_signal.connect(lambda msg: log_view.appendPlainText(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}"))
    t1_layout.addWidget(log_view, 1)
    tabs.addTab(tab1, "")

    # --- Tab 2: Models & Keys ---
    tab2 = QtWidgets.QWidget()
    form = QtWidgets.QFormLayout(tab2)

    lbl_ui_lang = QtWidgets.QLabel()
    settings_lang_combo = QtWidgets.QComboBox()
    for lang in AppLanguage:
        settings_lang_combo.addItem("", lang)
    form.addRow(lbl_ui_lang, settings_lang_combo)

    lbl_voice_lang = QtWidgets.QLabel()
    voice_lang_combo = QtWidgets.QComboBox()
    for pref in VoiceLanguagePreference:
        voice_lang_combo.addItem("", pref)
    voice_lang_combo.currentIndexChanged.connect(
        lambda idx: orch.set_voice_language_preference(voice_lang_combo.itemData(idx))
    )
    form.addRow(lbl_voice_lang, voice_lang_combo)

    lbl_live_model = QtWidgets.QLabel()
    live_model_edit = QtWidgets.QLineEdit(orch.config.live_provider.model)
    live_model_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "model", v.strip()), orch.save_config()))
    form.addRow(lbl_live_model, live_model_edit)

    lbl_live_url = QtWidgets.QLabel()
    live_url_edit = QtWidgets.QLineEdit(orch.config.live_provider.base_url or "")
    live_url_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "base_url", v.strip() or None), orch.save_config()))
    form.addRow(lbl_live_url, live_url_edit)

    lbl_worker_provider = QtWidgets.QLabel()
    worker_provider_combo = QtWidgets.QComboBox()
    for i, p in enumerate(ProviderKind):
        worker_provider_combo.addItem(p.display_name, p)
        if p == orch.config.worker_provider.kind:
            worker_provider_combo.setCurrentIndex(i)
    lbl_worker_model = QtWidgets.QLabel()
    worker_model_edit = QtWidgets.QLineEdit(orch.config.worker_provider.model)
    lbl_worker_url = QtWidgets.QLabel()
    worker_url_edit = QtWidgets.QLineEdit(orch.config.worker_provider.base_url or "")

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
    form.addRow(lbl_worker_provider, worker_provider_combo)
    form.addRow(lbl_worker_model, worker_model_edit)
    form.addRow(lbl_worker_url, worker_url_edit)

    lbl_diff = QtWidgets.QLabel()
    diff_spin = QtWidgets.QSpinBox()
    diff_spin.setRange(1, 30)
    diff_spin.setValue(int(orch.config.frame_diff_threshold))
    diff_spin.valueChanged.connect(lambda v: (setattr(orch.config, "frame_diff_threshold", float(v)), orch.save_config()))
    form.addRow(lbl_diff, diff_spin)

    lbl_hb = QtWidgets.QLabel()
    heartbeat_spin = QtWidgets.QSpinBox()
    heartbeat_spin.setRange(2, 15)
    heartbeat_spin.setSuffix(" s")
    heartbeat_spin.setValue(int(orch.config.idle_heartbeat_seconds))
    heartbeat_spin.valueChanged.connect(lambda v: (setattr(orch.config, "idle_heartbeat_seconds", float(v)), orch.save_config()))
    form.addRow(lbl_hb, heartbeat_spin)

    key_inputs: list[tuple[ProviderKind, QtWidgets.QLineEdit, QtWidgets.QPushButton]] = []
    for provider in ProviderKind:
        row = QtWidgets.QHBoxLayout()
        inp = QtWidgets.QLineEdit()
        inp.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        save_btn = QtWidgets.QPushButton()
        save_btn.clicked.connect(lambda _=False, p=provider, e=inp: (orch.save_api_key(p, e.text()), e.clear()))
        row.addWidget(inp, 1)
        row.addWidget(save_btn)
        form.addRow(f"{provider.display_name} Key:", row)
        key_inputs.append((provider, inp, save_btn))

    reset_btn = QtWidgets.QPushButton()
    form.addRow("", reset_btn)
    tabs.addTab(tab2, "")

    # --- Tab 3: Trace Inspector ---
    tab3 = QtWidgets.QWidget()
    t3_layout = QtWidgets.QHBoxLayout(tab3)
    session_list = QtWidgets.QListWidget()
    event_list = QtWidgets.QListWidget()
    preview_label = QtWidgets.QLabel()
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
            preview_label.setText(orch.t("trace_preview_empty"))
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
    tabs.addTab(tab3, "")

    # System Tray Icon
    tray = QtWidgets.QSystemTrayIcon(app.style().standardIcon(QtWidgets.QStyle.StandardPixmap.SP_ComputerIcon), app)
    tray_menu = QtWidgets.QMenu()
    act_open = tray_menu.addAction("", window.showNormal)
    act_live = tray_menu.addAction("", lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop))
    act_stop = tray_menu.addAction("", lambda: asyncio.run_coroutine_threadsafe(orch.trigger_emergency_stop("System Tray"), loop))
    tray_menu.addSeparator()
    act_quit = tray_menu.addAction("", app.quit)
    tray.setContextMenu(tray_menu)
    tray.show()

    syncing_lang = [False]

    def retranslate_ui() -> None:
        syncing_lang[0] = True
        try:
            t = orch.t
            hud.set_language(orch.resolved_language)
            if not orch.is_live_active:
                hud.update_state(LiveSessionState.IDLE, orch.config.operating_mode, orch.config.dry_run, t("hud_ready"))

            window.setWindowTitle(t("window_title"))
            tabs.setTabText(0, t("tab_live"))
            tabs.setTabText(1, t("tab_models"))
            tabs.setTabText(2, t("tab_trace"))

            title_lbl.setText(t("header_hint"))
            live_btn.setText(t("btn_live"))
            hud_btn.setText(t("btn_hud"))

            mode_combo.setItemText(0, t("mode_guide_full"))
            mode_combo.setItemText(1, t("mode_act_full"))
            trig_combo.setItemText(0, t("trigger_toggle"))
            trig_combo.setItemText(1, t("trigger_ptt"))
            audio_combo.setItemText(0, t("audio_speaker"))
            audio_combo.setItemText(1, t("audio_headset"))
            dry_check.setText(t("dry_run"))

            goal_input.setPlaceholderText(t("worker_placeholder"))
            dispatch_btn.setText(t("btn_dispatch"))
            btn_overlay.setText(t("diag_overlay"))
            btn_capture.setText(t("diag_capture"))
            btn_uia.setText(t("diag_uia"))
            btn_gate.setText(t("diag_gate"))
            if not has_cap[0]:
                cap_label.setText(t("last_capture_empty"))
            if not has_uia[0]:
                uia_label.setText(t("last_uia_empty"))

            lang_labels = {
                AppLanguage.SYSTEM: t("lang_system"),
                AppLanguage.ZH_HANS: t("lang_zh"),
                AppLanguage.EN: t("lang_en"),
            }
            for combo in (header_lang_combo, settings_lang_combo):
                for idx in range(combo.count()):
                    lang_item: AppLanguage = combo.itemData(idx)
                    combo.setItemText(idx, lang_labels[lang_item])
                    if lang_item == orch.config.app_language:
                        combo.setCurrentIndex(idx)

            voice_labels = {
                VoiceLanguagePreference.FOLLOW_UI: t("voice_follow_ui"),
                VoiceLanguagePreference.AUTO_DETECT: t("voice_auto"),
                VoiceLanguagePreference.ZH_HANS: t("voice_zh"),
                VoiceLanguagePreference.EN: t("voice_en"),
            }
            for idx in range(voice_lang_combo.count()):
                pref_item: VoiceLanguagePreference = voice_lang_combo.itemData(idx)
                voice_lang_combo.setItemText(idx, voice_labels[pref_item])
                if pref_item == orch.config.voice_language_preference:
                    voice_lang_combo.setCurrentIndex(idx)

            lbl_ui_lang.setText(t("lbl_ui_lang"))
            lbl_voice_lang.setText(t("lbl_voice_lang"))
            lbl_live_model.setText(t("lbl_live_model"))
            lbl_live_url.setText(t("lbl_live_url"))
            lbl_worker_provider.setText(t("lbl_worker_provider"))
            lbl_worker_model.setText(t("lbl_worker_model"))
            lbl_worker_url.setText(t("lbl_worker_url"))
            lbl_diff.setText(t("lbl_diff_threshold"))
            lbl_hb.setText(t("lbl_heartbeat"))
            reset_btn.setText(t("btn_reset"))

            for p, inp, btn in key_inputs:
                configured = orch.credentials.api_key(p) is not None
                inp.setPlaceholderText(t("key_configured") if configured else f"Paste {p.env_var}...")
                btn.setText(t("btn_save"))

            preview_label.setText(t("trace_preview_empty"))
            act_open.setText(t("tray_open"))
            act_live.setText(t("tray_live"))
            act_stop.setText(t("tray_stop"))
            act_quit.setText(t("tray_quit"))
        finally:
            syncing_lang[0] = False

    def _on_lang_selected(combo: QtWidgets.QComboBox, idx: int) -> None:
        if syncing_lang[0] or idx < 0:
            return
        lang_item: AppLanguage = combo.itemData(idx)
        orch.set_app_language(lang_item)
        retranslate_ui()

    header_lang_combo.currentIndexChanged.connect(lambda idx: _on_lang_selected(header_lang_combo, idx))
    settings_lang_combo.currentIndexChanged.connect(lambda idx: _on_lang_selected(settings_lang_combo, idx))
    reset_btn.clicked.connect(lambda: (orch.reset_config(), retranslate_ui()))

    retranslate_ui()
    orch.start_monitors()
    window.show()
    exit_code = app.exec()
    orch.stop_monitors()
    loop.call_soon_threadsafe(loop.stop)
    raise SystemExit(exit_code)


if __name__ == "__main__":
    main()
