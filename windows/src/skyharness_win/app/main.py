from __future__ import annotations

import asyncio
import sys
import threading
from datetime import datetime
from pathlib import Path

from ..core.config import (
    DEFAULT_DOUBAO_ARK_BASE_URL,
    DEFAULT_DOUBAO_ARK_MODEL,
    DEFAULT_DOUBAO_REALTIME_URL,
    DEFAULT_DOUBAO_SPEAKER,
    ProviderKind,
)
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
from ..overlay.theme import AURORA_GLASS, build_aurora_qss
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
        audio_level_signal = QtCore.Signal(float)
        error_banner_signal = QtCore.Signal(object)

    app = QtWidgets.QApplication(sys.argv)
    app.setApplicationName("SkyHarness for Windows")
    app.setStyleSheet(build_aurora_qss(AURORA_GLASS))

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
        on_audio_level=bridge.audio_level_signal.emit,
        on_error_banner=bridge.error_banner_signal.emit,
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
    bridge.audio_level_signal.connect(hud.set_audio_level)

    window = QtWidgets.QMainWindow()
    window.resize(900, 650)

    root = QtWidgets.QWidget()
    root.setObjectName("rootCanvas")
    root_layout = QtWidgets.QVBoxLayout(root)
    root_layout.setContentsMargins(16, 12, 16, 14)
    root_layout.setSpacing(12)
    window.setCentralWidget(root)

    # --- Top Compact Brand, Segmented Navigation & Language Capsule ---
    top_bar = QtWidgets.QHBoxLayout()
    top_bar.setSpacing(10)

    brand_lbl = QtWidgets.QLabel("<b>SkyHarness</b>")
    brand_lbl.setStyleSheet(f"font-size: 15px; color: {AURORA_GLASS.aurora_ice};")
    phase_lbl = QtWidgets.QLabel()
    phase_lbl.setObjectName("mutedLabel")
    top_bar.addWidget(brand_lbl)
    top_bar.addWidget(phase_lbl)
    top_bar.addStretch(1)

    nav_container = QtWidgets.QFrame()
    nav_container.setObjectName("auroraCard")
    nav_row = QtWidgets.QHBoxLayout(nav_container)
    nav_row.setContentsMargins(4, 3, 4, 3)
    nav_row.setSpacing(4)

    nav_btns: list[QtWidgets.QPushButton] = []
    for idx in range(3):
        b = QtWidgets.QPushButton()
        b.setObjectName("navPill")
        b.setProperty("active", idx == 0)
        nav_row.addWidget(b)
        nav_btns.append(b)
    top_bar.addWidget(nav_container)
    top_bar.addStretch(1)

    header_lang_combo = QtWidgets.QComboBox()
    for lang in AppLanguage:
        header_lang_combo.addItem("", lang)
    top_bar.addWidget(header_lang_combo)

    hud_btn = QtWidgets.QPushButton()
    hud_btn.clicked.connect(lambda: hud.hide() if hud.isVisible() else hud.show_top_center())
    top_bar.addWidget(hud_btn)

    live_btn = QtWidgets.QPushButton()
    live_btn.setObjectName("auroraPrimary")
    live_btn.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.toggle_live_session(), loop))
    top_bar.addWidget(live_btn)
    root_layout.addLayout(top_bar)

    stack = QtWidgets.QStackedWidget()
    root_layout.addWidget(stack, 1)

    def _switch_page(index: int) -> None:
        stack.setCurrentIndex(index)
        for i, btn in enumerate(nav_btns):
            btn.setProperty("active", i == index)
            btn.style().unpolish(btn)
            btn.style().polish(btn)

    for i, btn in enumerate(nav_btns):
        btn.clicked.connect(lambda _=False, idx=i: _switch_page(idx))

    # ================= Page 0: Command Console =================
    page_cmd = QtWidgets.QWidget()
    cmd_layout = QtWidgets.QVBoxLayout(page_cmd)
    cmd_layout.setContentsMargins(0, 0, 0, 0)
    cmd_layout.setSpacing(11)

    # Inline Error Banner
    error_banner = QtWidgets.QFrame()
    error_banner.setObjectName("errorBanner")
    err_row = QtWidgets.QHBoxLayout(error_banner)
    err_row.setContentsMargins(12, 8, 12, 8)
    err_lbl = QtWidgets.QLabel("")
    err_dismiss_btn = QtWidgets.QPushButton()
    err_dismiss_btn.clicked.connect(error_banner.hide)
    err_row.addWidget(err_lbl, 1)
    err_row.addWidget(err_dismiss_btn)
    error_banner.hide()
    cmd_layout.addWidget(error_banner)

    # Inline High-Risk Confirmation Banner
    confirm_banner = QtWidgets.QFrame()
    confirm_banner.setObjectName("confirmBanner")
    cf_row = QtWidgets.QHBoxLayout(confirm_banner)
    cf_row.setContentsMargins(12, 9, 12, 9)
    cf_lbl = QtWidgets.QLabel("")
    cf_ok_btn = QtWidgets.QPushButton()
    cf_ok_btn.setObjectName("auroraPrimary")
    cf_ok_btn.clicked.connect(lambda: loop.call_soon_threadsafe(orch.resolve_confirmation, True))
    cf_no_btn = QtWidgets.QPushButton()
    cf_no_btn.clicked.connect(lambda: loop.call_soon_threadsafe(orch.resolve_confirmation, False))
    cf_row.addWidget(cf_lbl, 1)
    cf_row.addWidget(cf_ok_btn)
    cf_row.addWidget(cf_no_btn)
    confirm_banner.hide()
    cmd_layout.addWidget(confirm_banner)

    # Hero Status Strip Card
    hero_card = QtWidgets.QFrame()
    hero_card.setObjectName("auroraCard")
    hero_row = QtWidgets.QHBoxLayout(hero_card)
    hero_row.setContentsMargins(14, 11, 14, 11)
    hero_sub = QtWidgets.QLabel()
    hero_sub.setStyleSheet("font-size: 13.5px; font-weight: 600;")
    hero_stop_btn = QtWidgets.QPushButton()
    hero_stop_btn.setObjectName("auroraDanger")
    hero_stop_btn.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.trigger_emergency_stop("Command bar"), loop))
    hero_stop_btn.hide()
    hero_row.addWidget(hero_sub, 1)
    hero_row.addWidget(hero_stop_btn)
    cmd_layout.addWidget(hero_card)

    # Centerpiece: Live Intent & Execution Timeline Card
    timeline_card = QtWidgets.QFrame()
    timeline_card.setObjectName("auroraCard")
    tl_layout = QtWidgets.QVBoxLayout(timeline_card)
    tl_layout.setContentsMargins(14, 12, 14, 12)
    tl_layout.setSpacing(8)

    tl_head = QtWidgets.QHBoxLayout()
    tl_title = QtWidgets.QLabel()
    tl_title.setObjectName("mutedLabel")
    tl_clear_btn = QtWidgets.QPushButton()
    tl_head.addWidget(tl_title)
    tl_head.addStretch(1)
    tl_head.addWidget(tl_clear_btn)
    tl_layout.addLayout(tl_head)

    tl_empty = QtWidgets.QLabel()
    tl_empty.setObjectName("mutedLabel")
    tl_empty.setAlignment(QtCore.Qt.AlignmentFlag.AlignCenter)
    tl_layout.addWidget(tl_empty)

    timeline_list = QtWidgets.QListWidget()
    timeline_list.hide()
    tl_layout.addWidget(timeline_list, 1)

    def _clear_timeline() -> None:
        timeline_list.clear()
        timeline_list.hide()
        tl_empty.show()

    tl_clear_btn.clicked.connect(_clear_timeline)
    cmd_layout.addWidget(timeline_card, 1)

    # Bottom Command & Mode Control Dock
    dock_card = QtWidgets.QFrame()
    dock_card.setObjectName("auroraCard")
    dock_layout = QtWidgets.QVBoxLayout(dock_card)
    dock_layout.setContentsMargins(12, 10, 12, 10)
    dock_layout.setSpacing(9)

    worker_row = QtWidgets.QHBoxLayout()
    goal_input = QtWidgets.QLineEdit()
    dispatch_btn = QtWidgets.QPushButton()
    dispatch_btn.setObjectName("auroraPrimary")

    def _dispatch_goal() -> None:
        goal = goal_input.text().strip()
        if goal:
            goal_input.clear()
            asyncio.run_coroutine_threadsafe(orch.start_worker_task(goal), loop)

    goal_input.returnPressed.connect(_dispatch_goal)
    dispatch_btn.clicked.connect(_dispatch_goal)
    worker_row.addWidget(goal_input, 1)
    worker_row.addWidget(dispatch_btn)
    dock_layout.addLayout(worker_row)

    controls_row = QtWidgets.QHBoxLayout()
    controls_row.setSpacing(8)

    mode_combo = QtWidgets.QComboBox()
    mode_combo.addItems(["", ""])
    mode_combo.setCurrentIndex(0 if orch.config.operating_mode == OperatingMode.GUIDE else 1)
    mode_combo.currentIndexChanged.connect(
        lambda idx: (
            setattr(orch.config, "operating_mode", OperatingMode.GUIDE if idx == 0 else OperatingMode.ACT),
            orch.save_config(),
        )
    )
    controls_row.addWidget(mode_combo)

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
    controls_row.addWidget(trig_combo)

    audio_combo = QtWidgets.QComboBox()
    audio_combo.addItems(["", ""])
    audio_combo.setCurrentIndex(0 if orch.config.audio_monitoring_mode == AudioMonitoringMode.SPEAKER else 1)
    audio_combo.currentIndexChanged.connect(
        lambda idx: orch.set_audio_monitoring_mode(
            AudioMonitoringMode.SPEAKER if idx == 0 else AudioMonitoringMode.HEADSET
        )
    )
    controls_row.addWidget(audio_combo)

    dry_check = QtWidgets.QCheckBox()
    dry_check.setChecked(orch.config.dry_run)
    dry_check.toggled.connect(lambda v: (setattr(orch.config, "dry_run", v), orch.save_config()))
    controls_row.addWidget(dry_check)

    controls_row.addStretch(1)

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
                    color_hex=AURORA_GLASS.aurora_cyan,
                    from_point=NormalizedPoint(240, 180),
                    ttl_seconds=4.5,
                )
            ),
        )
    )
    controls_row.addWidget(btn_overlay)

    btn_capture = QtWidgets.QPushButton()
    btn_capture.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_screen_capture_demo(), loop))
    controls_row.addWidget(btn_capture)

    btn_uia = QtWidgets.QPushButton()
    btn_uia.clicked.connect(lambda: asyncio.run_coroutine_threadsafe(orch.run_uia_demo(), loop))
    controls_row.addWidget(btn_uia)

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
    controls_row.addWidget(btn_gate)
    dock_layout.addLayout(controls_row)

    # Kbd Footer Row
    kbd_row = QtWidgets.QHBoxLayout()
    kbd_row.setSpacing(6)
    for key_cap in ("Ctrl+Space", "Right Alt", "Esc×2"):
        cap = QtWidgets.QLabel(key_cap)
        cap.setObjectName("kbdCap")
        kbd_row.addWidget(cap)
    kbd_row.addStretch(1)
    cap_status = QtWidgets.QLabel()
    cap_status.setObjectName("mutedLabel")
    kbd_row.addWidget(cap_status)
    dock_layout.addLayout(kbd_row)
    cmd_layout.addWidget(dock_card)
    stack.addWidget(page_cmd)

    # ================= Page 1: Aurora Settings =================
    page_settings = QtWidgets.QScrollArea()
    page_settings.setWidgetResizable(True)
    page_settings.setFrameShape(QtWidgets.QFrame.Shape.NoFrame)
    settings_inner = QtWidgets.QFrame()
    settings_inner.setObjectName("auroraCard")
    form = QtWidgets.QFormLayout(settings_inner)
    form.setContentsMargins(18, 16, 18, 16)
    form.setSpacing(10)

    preset_row = QtWidgets.QHBoxLayout()
    btn_preset_doubao = QtWidgets.QPushButton()
    btn_preset_doubao.setObjectName("auroraPrimary")
    btn_preset_hybrid = QtWidgets.QPushButton()
    btn_preset_gemini = QtWidgets.QPushButton()
    preset_row.addWidget(btn_preset_doubao)
    preset_row.addWidget(btn_preset_hybrid)
    preset_row.addWidget(btn_preset_gemini)
    preset_row.addStretch(1)
    form.addRow("Presets:", preset_row)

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

    lbl_live_provider = QtWidgets.QLabel()
    live_provider_combo = QtWidgets.QComboBox()
    for i, lp in enumerate((ProviderKind.GEMINI, ProviderKind.DOUBAO)):
        live_provider_combo.addItem(lp.display_name, lp)
        if lp == orch.config.live_provider.kind:
            live_provider_combo.setCurrentIndex(i)
    form.addRow(lbl_live_provider, live_provider_combo)

    lbl_live_model = QtWidgets.QLabel()
    live_model_edit = QtWidgets.QLineEdit(orch.config.live_provider.model)
    live_model_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "model", v.strip()), orch.save_config()))
    form.addRow(lbl_live_model, live_model_edit)

    lbl_doubao_app_id = QtWidgets.QLabel()
    doubao_app_id_edit = QtWidgets.QLineEdit(orch.config.live_provider.app_id or "")
    doubao_app_id_edit.setPlaceholderText("Volcengine Speech App ID")
    doubao_app_id_edit.textChanged.connect(
        lambda v: (setattr(orch.config.live_provider, "app_id", v.strip() or None), orch.save_config())
    )
    form.addRow(lbl_doubao_app_id, doubao_app_id_edit)

    lbl_doubao_speaker = QtWidgets.QLabel()
    doubao_speaker_edit = QtWidgets.QLineEdit(orch.config.live_provider.speaker or DEFAULT_DOUBAO_SPEAKER)
    doubao_speaker_edit.textChanged.connect(
        lambda v: (setattr(orch.config.live_provider, "speaker", v.strip() or None), orch.save_config())
    )
    form.addRow(lbl_doubao_speaker, doubao_speaker_edit)

    lbl_live_url = QtWidgets.QLabel()
    live_url_edit = QtWidgets.QLineEdit(orch.config.live_provider.base_url or "")
    live_url_edit.textChanged.connect(lambda v: (setattr(orch.config.live_provider, "base_url", v.strip() or None), orch.save_config()))
    form.addRow(lbl_live_url, live_url_edit)

    def _on_live_provider(idx: int) -> None:
        kind: ProviderKind = live_provider_combo.itemData(idx)
        orch.config.live_provider.kind = kind
        if kind == ProviderKind.DOUBAO:
            live_model_edit.setText("volc.speech.dialog")
            live_url_edit.setText(DEFAULT_DOUBAO_REALTIME_URL)
        else:
            live_model_edit.setText("gemini-4-live")
            live_url_edit.setText("")
        orch.save_config()

    live_provider_combo.currentIndexChanged.connect(_on_live_provider)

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
            ProviderKind.GEMINI: ("gemini-3.5-flash-lite", ""),
            ProviderKind.DOUBAO: (DEFAULT_DOUBAO_ARK_MODEL, DEFAULT_DOUBAO_ARK_BASE_URL),
            ProviderKind.ANTHROPIC: ("claude-sonnet-4-20250514", ""),
            ProviderKind.OPENAI_COMPATIBLE: ("gpt-4.1", ""),
        }
        model_id, url_val = defaults[kind]
        worker_model_edit.setText(model_id)
        worker_url_edit.setText(url_val)
        orch.save_config()

    worker_provider_combo.currentIndexChanged.connect(_on_worker_provider)
    worker_model_edit.textChanged.connect(lambda v: (setattr(orch.config.worker_provider, "model", v.strip()), orch.save_config()))
    worker_url_edit.textChanged.connect(lambda v: (setattr(orch.config.worker_provider, "base_url", v.strip() or None), orch.save_config()))
    form.addRow(lbl_worker_provider, worker_provider_combo)
    form.addRow(lbl_worker_model, worker_model_edit)
    form.addRow(lbl_worker_url, worker_url_edit)

    def _sync_fields_from_config() -> None:
        for i in range(live_provider_combo.count()):
            if live_provider_combo.itemData(i) == orch.config.live_provider.kind:
                live_provider_combo.blockSignals(True)
                live_provider_combo.setCurrentIndex(i)
                live_provider_combo.blockSignals(False)
        for i in range(worker_provider_combo.count()):
            if worker_provider_combo.itemData(i) == orch.config.worker_provider.kind:
                worker_provider_combo.blockSignals(True)
                worker_provider_combo.setCurrentIndex(i)
                worker_provider_combo.blockSignals(False)
        live_model_edit.setText(orch.config.live_provider.model)
        live_url_edit.setText(orch.config.live_provider.base_url or "")
        worker_model_edit.setText(orch.config.worker_provider.model)
        worker_url_edit.setText(orch.config.worker_provider.base_url or "")

    btn_preset_doubao.clicked.connect(lambda: (orch.apply_doubao_full_stack_preset(), _sync_fields_from_config()))
    btn_preset_hybrid.clicked.connect(lambda: (orch.apply_hybrid_preset(), _sync_fields_from_config()))
    btn_preset_gemini.clicked.connect(lambda: (orch.apply_gemini_full_stack_preset(), _sync_fields_from_config()))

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

    speech_row = QtWidgets.QHBoxLayout()
    doubao_speech_inp = QtWidgets.QLineEdit()
    doubao_speech_inp.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
    doubao_speech_save = QtWidgets.QPushButton()
    doubao_speech_save.clicked.connect(
        lambda: (orch.save_doubao_speech_token(doubao_speech_inp.text()), doubao_speech_inp.clear())
    )
    speech_row.addWidget(doubao_speech_inp, 1)
    speech_row.addWidget(doubao_speech_save)
    lbl_doubao_speech_key = QtWidgets.QLabel()
    form.addRow(lbl_doubao_speech_key, speech_row)

    reset_btn = QtWidgets.QPushButton()
    reset_btn.setObjectName("auroraDanger")
    form.addRow("", reset_btn)
    page_settings.setWidget(settings_inner)
    stack.addWidget(page_settings)

    # ================= Page 2: Trace Inspector =================
    page_trace = QtWidgets.QWidget()
    t3_layout = QtWidgets.QHBoxLayout(page_trace)
    t3_layout.setContentsMargins(0, 0, 0, 0)
    t3_layout.setSpacing(12)

    s_card = QtWidgets.QFrame()
    s_card.setObjectName("auroraCard")
    s_layout = QtWidgets.QVBoxLayout(s_card)
    session_list = QtWidgets.QListWidget()
    s_layout.addWidget(session_list)
    t3_layout.addWidget(s_card, 1)

    e_card = QtWidgets.QFrame()
    e_card.setObjectName("auroraCard")
    e_layout = QtWidgets.QVBoxLayout(e_card)
    event_list = QtWidgets.QListWidget()
    preview_label = QtWidgets.QLabel()
    preview_label.setObjectName("mutedLabel")
    preview_label.setAlignment(QtCore.Qt.AlignmentFlag.AlignCenter)
    e_layout.addWidget(event_list, 2)
    e_layout.addWidget(preview_label, 1)
    t3_layout.addWidget(e_card, 2)
    stack.addWidget(page_trace)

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

    # Connect Timeline & State Signals
    def _on_log(msg: str) -> None:
        tl_empty.hide()
        timeline_list.show()
        timeline_list.insertItem(0, f"[{datetime.now().strftime('%H:%M:%S')}]  {msg}")
        while timeline_list.count() > 80:
            timeline_list.takeItem(timeline_list.count() - 1)

    def _on_hud_update(state: LiveSessionState, _mode: OperatingMode, _dry: bool, subtitle: str, awaiting: bool) -> None:
        phase = state.visual_phase
        phase_lbl.setText(f"· {orch.t(f'phase_{phase.value}')}")
        hero_sub.setText(subtitle)
        hero_stop_btn.setVisible(phase.value == "executing")
        confirm_banner.setVisible(awaiting)
        if awaiting:
            cf_lbl.setText(f"{orch.t('confirm_banner_title')} · {subtitle}")

    def _on_error_banner(msg: object) -> None:
        if msg:
            err_lbl.setText(str(msg))
            error_banner.show()
        else:
            error_banner.hide()

    bridge.log_signal.connect(_on_log)
    bridge.hud_signal.connect(_on_hud_update)
    bridge.error_banner_signal.connect(_on_error_banner)
    bridge.capture_summary_signal.connect(cap_status.setText)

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
                hero_sub.setText(t("hud_ready"))
                phase_lbl.setText(f"· {t('phase_standby')}")

            window.setWindowTitle(t("window_title"))
            nav_btns[0].setText(t("nav_command"))
            nav_btns[1].setText(t("nav_settings"))
            nav_btns[2].setText(t("nav_traces"))

            live_btn.setText(t("btn_live"))
            hud_btn.setText(t("btn_hud"))
            hero_stop_btn.setText(f"{t('hud_stop')}  Esc×2")
            err_dismiss_btn.setText(t("error_dismiss"))
            cf_ok_btn.setText(t("hud_confirm"))
            cf_no_btn.setText(t("hud_cancel"))

            tl_title.setText(t("timeline_header"))
            tl_clear_btn.setText(t("timeline_clear"))
            tl_empty.setText(f"{t('timeline_empty_title')}\n{t('timeline_empty_subtitle')}")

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

            btn_preset_doubao.setText(t("preset_doubao"))
            btn_preset_hybrid.setText(t("preset_hybrid"))
            btn_preset_gemini.setText(t("preset_gemini"))
            lbl_ui_lang.setText(t("lbl_ui_lang"))
            lbl_voice_lang.setText(t("lbl_voice_lang"))
            lbl_live_provider.setText(t("lbl_live_provider"))
            lbl_live_model.setText(t("lbl_live_model"))
            lbl_doubao_app_id.setText(t("lbl_doubao_app_id"))
            lbl_doubao_speaker.setText(t("lbl_doubao_speaker"))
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
            lbl_doubao_speech_key.setText(t("key_doubao_speech"))
            doubao_speech_inp.setPlaceholderText(
                t("key_configured") if orch.has_doubao_speech_token() else "Paste VOLC_SPEECH_ACCESS_KEY..."
            )
            doubao_speech_save.setText(t("btn_save"))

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
