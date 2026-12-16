from __future__ import annotations

import asyncio
import base64
import json
from pathlib import Path

import pytest
from PIL import Image

from skyharness_win.cli.eval_cli import main as eval_cli_main
from skyharness_win.control.interrupts import DoubleEscapeDetector, PhysicalTakeoverDetector
from skyharness_win.control.win32_input import resolve_vk_code
from skyharness_win.core.config import ConfigStore, ProviderEndpointConfig, ProviderKind, SkyConfig
from skyharness_win.core.geometry import CoordinateMapper, DisplayGeometry, NormalizedPoint, NormalizedRect, ScreenRect
from skyharness_win.core.i18n import AppLanguage, L10n, ResolvedLanguage, VoiceLanguagePreference
from skyharness_win.core.models import (
    AnnotationItem,
    AudioMonitoringMode,
    ControlAction,
    KeyModifier,
    OperatingMode,
    RealtimeToolCall,
    UIElementNode,
    WindowSnapshot,
    WorkerObservation,
    WorkerStepResult,
)
from skyharness_win.core.safety import HighRiskCategory, SafetyEvaluationContext, SafetyPolicyEngine
from skyharness_win.live.audio_pipeline import AdaptiveEchoGate, compute_pcm16_rms
from skyharness_win.live.gemini_live import GeminiLiveClient, ReconnectBackoffPolicy
from skyharness_win.trace.recorder import TraceLoader, TraceRecorder
from skyharness_win.vision.adaptive_filter import AdaptiveFrameFilter
from skyharness_win.vision.capture import apply_privacy_masks
from skyharness_win.worker.dispatcher import FastPathToolDispatcher
from skyharness_win.worker.providers import WorkerResponseParser
from skyharness_win.worker.runner import WorkerEnvironment, WorkerSnapshotBundle, WorkerTaskRunner


def test_coordinate_mapper_multi_monitor_and_sendinput_abs() -> None:
    secondary = DisplayGeometry(display_id=2, global_frame=ScreenRect(-1920, 120, 1920, 1080), scale_factor=1.5)
    pt = NormalizedPoint(250, 500)
    vx, vy = CoordinateMapper.normalized_to_virtual_pixel(pt, secondary)
    assert vx == -1440
    assert vy == 660

    back = CoordinateMapper.virtual_pixel_to_normalized(vx, vy, secondary)
    assert abs(back.x - 250.0) < 0.01
    assert abs(back.y - 500.0) < 0.01

    virtual_desktop = ScreenRect(-1920, 0, 3840, 1080)
    ax, ay = CoordinateMapper.virtual_pixel_to_sendinput_abs(-1920, 0, virtual_desktop)
    assert (ax, ay) == (0, 0)
    ax2, ay2 = CoordinateMapper.virtual_pixel_to_sendinput_abs(1919, 1079, virtual_desktop)
    assert (ax2, ay2) == (65535, 65535)


def test_privacy_window_pixel_masking() -> None:
    img = Image.new("RGB", (400, 200), color=(255, 255, 255))
    display_frame = ScreenRect(0, 0, 400, 200)
    blocked = [ScreenRect(50, 40, 100, 80)]

    masked, count = apply_privacy_masks(img, display_frame, blocked)
    assert count == 1
    assert masked.getpixel((100, 80)) == (12, 14, 18)
    assert masked.getpixel((10, 10)) == (255, 255, 255)


def test_safety_policy_engine_windows_rules() -> None:
    engine = SafetyPolicyEngine()

    # Guide mode downgrades mutating click
    d_guide = engine.evaluate(
        ControlAction(kind="click", point=NormalizedPoint(500, 500), target_hint="OK"),
        SafetyEvaluationContext(mode=OperatingMode.GUIDE),
    )
    assert d_guide.verdict == "downgradeToHighlight"

    # Password UIA control hard-blocked
    pw_node = UIElementNode(id="uia-7", control_type="EditControl", name="Password", is_password=True)
    d_pw = engine.evaluate(
        ControlAction(kind="typeText", text="hunter2"),
        SafetyEvaluationContext(mode=OperatingMode.ACT, focused_element=pw_node),
    )
    assert d_pw.verdict == "block"

    # Protected password manager process hard-blocked
    d_proc = engine.evaluate(
        ControlAction(kind="click", point=NormalizedPoint(200, 200)),
        SafetyEvaluationContext(mode=OperatingMode.ACT, active_process_name="KeePassXC.exe"),
    )
    assert d_proc.verdict == "block"

    # High-risk Shift+Delete, Send, Chinese payment require confirmation
    d_del = engine.evaluate(
        ControlAction(kind="keyCombo", key="delete", modifiers=(KeyModifier.SHIFT,)),
        SafetyEvaluationContext(mode=OperatingMode.ACT),
    )
    assert d_del.verdict == "requireConfirmation"
    assert d_del.category == HighRiskCategory.DESTRUCTIVE_FILE_ACTION

    d_pay = engine.evaluate(
        ControlAction(kind="click", point=NormalizedPoint(700, 800), target_hint="立即支付"),
        SafetyEvaluationContext(mode=OperatingMode.ACT),
    )
    assert d_pay.verdict == "requireConfirmation"
    assert d_pay.category == HighRiskCategory.PAYMENT_OR_PURCHASE

    # Benign click allowed
    d_ok = engine.evaluate(
        ControlAction(kind="click", point=NormalizedPoint(200, 200), target_hint="Next Page"),
        SafetyEvaluationContext(mode=OperatingMode.ACT),
    )
    assert d_ok.verdict == "allow"


def test_double_escape_and_physical_takeover_and_vk_codes() -> None:
    esc = DoubleEscapeDetector(interval_ms=450)
    assert esc.register_escape_press(10.0) is False
    assert esc.register_escape_press(10.8) is False
    assert esc.register_escape_press(11.1) is True
    assert esc.register_escape_press(11.2) is False

    takeover = PhysicalTakeoverDetector(movement_threshold_px=48.0, synthetic_grace_window_seconds=0.14)
    takeover.record_synthetic_move(500.0, 500.0, 100.0)
    assert takeover.observe_pointer_move(502.0, 501.0, 100.05, is_agent_executing=True) is False
    assert takeover.observe_pointer_move(620.0, 500.0, 100.25, is_agent_executing=True) is True
    assert takeover.observe_pointer_move(900.0, 900.0, 101.0, is_agent_executing=False) is False

    assert resolve_vk_code("enter") == 0x0D
    assert resolve_vk_code("c") == 0x43
    assert resolve_vk_code("f4") == 0x73


def test_gemini_live_parser_and_fast_path_dispatcher() -> None:
    pcm = base64.b64encode(b"\x01\x02\x03\x04").decode("ascii")
    payload = {
        "serverContent": {
            "interrupted": True,
            "inputTranscription": {"text": "帮我高亮设置", "finished": True},
            "outputTranscription": {"text": "好的", "finished": False},
            "modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": pcm}}]},
        },
        "toolCall": {
            "functionCalls": [
                {
                    "id": "call-99",
                    "name": "highlight_region",
                    "args": {"x": 100, "y": 200, "width": 80, "height": 40, "label": "Settings"},
                }
            ]
        },
    }
    events = GeminiLiveClient.parse_server_message(json.dumps(payload).encode("utf-8"))
    assert len(events) == 5
    tool_evt = next(e for e in events if e.kind == "toolCallRequested")
    assert tool_evt.tool_call is not None
    cmd = FastPathToolDispatcher.parse(tool_evt.tool_call)
    assert cmd.kind == "controlAction"
    assert cmd.action is not None and cmd.action.kind == "annotate"
    assert cmd.action.annotation is not None and cmd.action.annotation.label == "Settings"

    confirm_cmd = FastPathToolDispatcher.parse(
        RealtimeToolCall(id="c1", name="confirm_pending_action", arguments_json='{"approved": true}')
    )
    assert confirm_cmd.kind == "confirmPendingAction" and confirm_cmd.approved is True


def test_worker_prompt_redacts_password_controls_and_parses_fenced_json() -> None:
    root = UIElementNode(
        id="uia-0",
        control_type="WindowControl",
        name="Sign In",
        frame=NormalizedRect(0, 0, 1000, 1000),
        children=[
            UIElementNode(
                id="uia-1",
                control_type="EditControl",
                name="Username",
                frame=NormalizedRect(100, 100, 200, 30),
            ),
            UIElementNode(
                id="uia-2",
                control_type="EditControl",
                name="Master Secret",
                frame=NormalizedRect(100, 150, 200, 30),
                is_password=True,
            ),
        ],
    )
    snap = WindowSnapshot("Edge", "msedge.exe", 42, "Sign In", root, 3)
    obs = WorkerObservation("Sign in", 1, None, DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080)), snap)
    prompt = WorkerResponseParser.build_user_prompt(obs)
    assert "Username" in prompt
    assert "Master Secret" not in prompt

    raw = '```json\n{"thought":"Click login","isCompleted":false,"summary":null,"action":{"clickElement":{"elementID":"uia-1","fallbackPoint":{"x":120,"y":240},"targetHint":"Login"}}}\n```'
    step = WorkerResponseParser.parse_step(raw, latency_ms=215)
    assert step.thought == "Click login"
    assert step.action is not None
    assert step.action.kind == "clickElement"
    assert step.action.element_id == "uia-1"


@pytest.mark.asyncio
async def test_worker_task_runner_steering_and_confirmation_gate() -> None:
    class ScriptedProvider:
        endpoint = ProviderEndpointConfig(ProviderKind.GEMINI, "mock")

        def __init__(self) -> None:
            self.observations: list[WorkerObservation] = []
            self._steps = [
                WorkerStepResult(
                    thought="Click search",
                    action=ControlAction(kind="click", point=NormalizedPoint(400, 120), target_hint="Search"),
                ),
                WorkerStepResult(
                    thought="Click Send",
                    action=ControlAction(kind="click", point=NormalizedPoint(820, 760), target_hint="Send Email"),
                ),
                WorkerStepResult(thought="Done", is_completed=True, summary="Email sent"),
            ]

        async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
            self.observations.append(observation)
            return self._steps.pop(0)

    runner = WorkerTaskRunner()
    provider = ScriptedProvider()
    executed: list[ControlAction] = []
    annotations: list[AnnotationItem] = []
    geom = DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080))

    async def _observe() -> WorkerSnapshotBundle:
        return WorkerSnapshotBundle(None, None, geom)

    async def _ctx(node: UIElementNode | None, intent: str) -> SafetyEvaluationContext:
        return SafetyEvaluationContext(mode=OperatingMode.ACT, target_element=node, spoken_intent=intent)

    async def _confirm(action: ControlAction, _reason: str, category: HighRiskCategory) -> bool:
        await runner.steer("CC Alex as well")
        return category == HighRiskCategory.MESSAGING and action.target_hint == "Send Email"

    async def _show(item: AnnotationItem) -> None:
        annotations.append(item)

    async def _exec(action: ControlAction, _g: DisplayGeometry, _u: WindowSnapshot | None) -> None:
        executed.append(action)

    async def _progress(_u: object) -> None:
        pass

    env = WorkerEnvironment(_observe, _ctx, _confirm, _show, _exec, _progress)
    outcome = await runner.run_task("Search and send email", provider, env, max_steps=5)
    assert outcome.kind == "completed"
    assert outcome.steps_executed == 2
    assert len(executed) == 2
    assert provider.observations[2].steering_notes == ["CC Alex as well"]


def test_trace_recorder_and_eval_cli_bench(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    recorder = TraceRecorder(tmp_path, session_id="win-test-session")
    snap_name = recorder.save_frame_snapshot(b"\xff\xd8\xff\xd9")
    recorder.record("sessionStarted", "Windows test started")
    recorder.record("screenCaptured", "Captured monitor", latency_ms=28, snapshot_file_name=snap_name)

    sessions = TraceLoader.list_sessions(tmp_path)
    assert len(sessions) == 1
    assert sessions[0].event_count == 2

    rc = eval_cli_main(["bench", str(recorder.session_directory), "--provider", "mock"])
    assert rc == 0
    captured = capsys.readouterr().out
    assert "Summary: valid=1/1" in captured


def test_config_store_round_trip(tmp_path: Path) -> None:
    store = ConfigStore(tmp_path / "config.json")
    cfg = SkyConfig(
        operating_mode=OperatingMode.ACT,
        audio_monitoring_mode=AudioMonitoringMode.HEADSET,
        dry_run=True,
        worker_provider=ProviderEndpointConfig(
            kind=ProviderKind.OPENAI_COMPATIBLE,
            model="qwen2.5-vl",
            base_url="http://127.0.0.1:11434/v1",
        ),
        frame_diff_threshold=9.5,
        idle_heartbeat_seconds=6.0,
    )
    store.save(cfg)
    loaded = store.load()
    assert loaded.operating_mode == OperatingMode.ACT
    assert loaded.audio_monitoring_mode == AudioMonitoringMode.HEADSET
    assert loaded.dry_run is True
    assert loaded.worker_provider.base_url == "http://127.0.0.1:11434/v1"
    assert loaded.frame_diff_threshold == 9.5
    assert loaded.idle_heartbeat_seconds == 6.0

    store.reset()
    assert store.load().operating_mode == OperatingMode.GUIDE


def test_adaptive_frame_filter_pil_fingerprints() -> None:
    flt = AdaptiveFrameFilter(change_threshold=6.0, idle_heartbeat_seconds=5.0)
    img1 = Image.new("RGB", (64, 64), color=(100, 100, 100))
    img_near = Image.new("RGB", (64, 64), color=(102, 102, 102))
    img_moved = Image.new("RGB", (64, 64), color=(150, 150, 150))

    fp1 = AdaptiveFrameFilter.grayscale_fingerprint_16x16(img1)
    fp_near = AdaptiveFrameFilter.grayscale_fingerprint_16x16(img_near)
    fp_moved = AdaptiveFrameFilter.grayscale_fingerprint_16x16(img_moved)

    assert flt.evaluate(fp1, 10.0).reason == "initial"
    assert flt.evaluate(fp_near, 11.0).should_emit is False
    assert flt.evaluate(fp_near, 12.0, force_refresh=True).reason == "forcedRefresh"
    assert flt.evaluate(fp_near, 14.0).should_emit is False
    assert flt.evaluate(fp_near, 17.5).reason == "idleHeartbeat"
    assert flt.evaluate(fp_moved, 18.0).reason == "motionDetected"


def test_adaptive_echo_gate_speaker_vs_headset() -> None:
    import array

    def make_pcm(amplitude: int, samples: int = 320) -> bytes:
        return array.array("h", [amplitude] * samples).tobytes()

    speaker_chunk = make_pcm(4000)  # ~0.122 RMS
    echo_mic = make_pcm(3000)  # ~0.091 RMS (below 1.75x speaker output -> suppressed)
    loud_human_mic = make_pcm(14000)  # ~0.427 RMS (breaks through for barge-in)
    quiet_human_mic = make_pcm(1200)  # ~0.036 RMS

    assert compute_pcm16_rms(speaker_chunk) > 0.1

    gate = AdaptiveEchoGate(mode=AudioMonitoringMode.SPEAKER, echo_ratio=1.75, hangover_seconds=0.25)
    gate.observe_output_chunk(speaker_chunk, timestamp=10.0)
    gate.observe_output_chunk(speaker_chunk, timestamp=10.05)

    # Suppress echo during playback and within 250ms hangover
    assert gate.should_transmit_input(echo_mic, timestamp=10.08, is_output_playing=True) is False
    assert gate.should_transmit_input(echo_mic, timestamp=10.20, is_output_playing=False) is False
    # Allow loud human voice to interrupt immediately
    assert gate.should_transmit_input(loud_human_mic, timestamp=10.08, is_output_playing=True) is True
    # After hangover passes, quiet speech passes freely
    assert gate.should_transmit_input(quiet_human_mic, timestamp=10.50, is_output_playing=False) is True

    # Headset mode always allows full-duplex input
    gate.mode = AudioMonitoringMode.HEADSET
    assert gate.should_transmit_input(quiet_human_mic, timestamp=10.08, is_output_playing=True) is True


def test_reconnect_backoff_and_session_resumption() -> None:
    policy = ReconnectBackoffPolicy(max_attempts=5, base_delay_seconds=1.0, max_delay_seconds=16.0)
    assert policy.delay_for_attempt(1) == 1.0
    assert policy.delay_for_attempt(3) == 4.0
    assert policy.delay_for_attempt(5) == 16.0
    assert policy.delay_for_attempt(6) is None
    assert ReconnectBackoffPolicy.is_non_retryable_error("HTTP 401 Unauthorized") is True
    assert ReconnectBackoffPolicy.is_non_retryable_error("Connection reset by peer") is False

    client = GeminiLiveClient()
    setup = client.build_setup_payload("hi", resumption_handle="hdl-123")
    assert setup["setup"]["sessionResumption"]["handle"] == "hdl-123"

    raw = json.dumps(
        {
            "sessionResumptionUpdate": {"newHandle": "hdl-456"},
            "goAway": {"timeLeft": "45s"},
        }
    ).encode("utf-8")
    evts = GeminiLiveClient.parse_server_message(raw)
    assert len(evts) == 2
    assert evts[0].kind == "sessionResumptionHandleUpdated" and evts[0].text == "hdl-456"
    assert evts[1].kind == "serverGoAway" and evts[1].delay_seconds == 45.0


def test_windows_i18n_and_backward_compatible_config(tmp_path: Path) -> None:
    assert AppLanguage.SYSTEM.resolved("zh_CN") == ResolvedLanguage.ZH_HANS
    assert AppLanguage.SYSTEM.resolved("en_US") == ResolvedLanguage.EN
    assert L10n.text("mode_guide", ResolvedLanguage.ZH_HANS) == "引导模式"
    assert L10n.text("mode_guide", ResolvedLanguage.EN) == "Guide"

    zh_inst = L10n.language_instruction(ResolvedLanguage.ZH_HANS, VoiceLanguagePreference.FOLLOW_UI)
    assert "Simplified Chinese" in zh_inst
    auto_inst = L10n.language_instruction(ResolvedLanguage.EN, VoiceLanguagePreference.AUTO_DETECT)
    assert "whichever spoken language" in auto_inst

    # Pre-i18n config file loads cleanly with defaults
    cfg_path = tmp_path / "legacy.json"
    cfg_path.write_text(json.dumps({"operatingMode": "act", "dryRun": True}), encoding="utf-8")
    loaded = ConfigStore(cfg_path).load()
    assert loaded.operating_mode == OperatingMode.ACT
    assert loaded.app_language == AppLanguage.SYSTEM
    assert loaded.voice_language_preference == VoiceLanguagePreference.FOLLOW_UI

    # Verify Windows 4-phase mapping & Aurora Glass theme QSS generation
    from skyharness_win.core.models import LiveSessionState, VoiceVisualPhase
    from skyharness_win.overlay.theme import AURORA_GLASS, build_aurora_qss

    assert LiveSessionState.IDLE.visual_phase == VoiceVisualPhase.STANDBY
    assert LiveSessionState.LISTENING.visual_phase == VoiceVisualPhase.LISTENING
    assert LiveSessionState.SPEAKING.visual_phase == VoiceVisualPhase.THINKING
    assert LiveSessionState.RUNNING_WORKER_TASK.visual_phase == VoiceVisualPhase.EXECUTING
    qss = build_aurora_qss(AURORA_GLASS)
    assert "#0B0F1A" in qss and "#38BDF8" in qss


def test_gemini_live_realtime_input_payloads_and_worker_retry_policy() -> None:
    from skyharness_win.worker.providers import WorkerRetryPolicy

    audio_payload = GeminiLiveClient.build_audio_input_payload(b"\x01\x02\x03\x04")
    assert "audio" in audio_payload["realtimeInput"]
    assert "mediaChunks" not in audio_payload["realtimeInput"]
    assert audio_payload["realtimeInput"]["audio"]["mimeType"] == "audio/pcm;rate=16000"

    video_payload = GeminiLiveClient.build_video_input_payload(b"\xff\xd8\xff\xd9")
    assert "video" in video_payload["realtimeInput"]
    assert "mediaChunks" not in video_payload["realtimeInput"]
    assert video_payload["realtimeInput"]["video"]["mimeType"] == "image/jpeg"

    official = WorkerRetryPolicy.gemini_candidate_models("gemini-4-hydrogen", None)
    assert official == ["gemini-4-hydrogen", "gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-3.7-flash"]

    custom = WorkerRetryPolicy.gemini_candidate_models("custom-model", "https://proxy.local")
    assert custom == ["custom-model"]

    assert WorkerRetryPolicy.should_try_fallback(503) is True
    assert WorkerRetryPolicy.should_try_fallback(404) is True
    assert WorkerRetryPolicy.should_try_fallback(401) is False

    raw_err = '{"error":{"code":503,"message":"High demand right now","status":"UNAVAILABLE"}}'
    assert WorkerRetryPolicy.extract_readable_error(raw_err) == "High demand right now"


def test_doubao_binary_protocol_intent_router_and_config_roundtrip(tmp_path: Path) -> None:
    import gzip
    import struct
    from skyharness_win.live.doubao_realtime import DoubaoBinaryProtocol, DoubaoEventCode, RealtimeSessionFactory
    from skyharness_win.worker.intent_router import DesktopVoiceIntentRouter

    # 1. StartConnection round-trip
    start_conn = DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.START_CONNECTION)
    dec_conn = DoubaoBinaryProtocol.decode_server_frame(start_conn)
    assert dec_conn is not None
    assert dec_conn.event_code == DoubaoEventCode.START_CONNECTION
    assert dec_conn.payload == b"{}"

    # 2. Raw PCM audio TaskRequest round-trip
    audio_frame = DoubaoBinaryProtocol.encode_client_audio_request("sess-win-1", b"\x10\x20\x30\x40")
    dec_audio = DoubaoBinaryProtocol.decode_server_frame(audio_frame)
    assert dec_audio is not None
    assert dec_audio.event_code == DoubaoEventCode.TASK_REQUEST
    assert dec_audio.session_or_connect_id == "sess-win-1"
    assert dec_audio.payload == b"\x10\x20\x30\x40"

    # 3. GZIP server response frame decode
    body = '{"content":"好的，正在打开抖音"}'.encode("utf-8")
    gz = gzip.compress(body)
    sid = b"sess-win-1"
    srv = (
        DoubaoBinaryProtocol.build_header(
            DoubaoBinaryProtocol.MSG_SERVER_FULL,
            DoubaoBinaryProtocol.FLAG_WITH_EVENT,
            DoubaoBinaryProtocol.SERIALIZATION_JSON,
            DoubaoBinaryProtocol.COMPRESSION_GZIP,
        )
        + struct.pack(">i", DoubaoEventCode.CHAT_RESPONSE)
        + struct.pack(">I", len(sid))
        + sid
        + struct.pack(">I", len(gz))
        + gz
    )
    dec_srv = DoubaoBinaryProtocol.decode_server_frame(srv)
    assert dec_srv is not None
    assert dec_srv.event_code == DoubaoEventCode.CHAT_RESPONSE
    assert dec_srv.payload == body

    # 4. DesktopVoiceIntentRouter
    assert DesktopVoiceIntentRouter.route("确认执行", is_awaiting_confirmation=True).approved is True
    assert DesktopVoiceIntentRouter.route("取消", is_awaiting_confirmation=True).approved is False
    assert DesktopVoiceIntentRouter.route("停止任务", is_worker_running=True).kind == "cancelWorker"
    assert DesktopVoiceIntentRouter.route("打开抖音").kind == "dispatchWorker"
    assert DesktopVoiceIntentRouter.route("你好呀").kind == "none"

    # 5. Config persistence & RealtimeSessionFactory
    store = ConfigStore(tmp_path / "doubao.json")
    cfg = SkyConfig(
        live_provider=ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model="volc.speech.dialog",
            base_url="wss://openspeech.bytedance.com/api/v3/realtime/dialogue",
            app_id="app-888",
            speaker="zh_female_vv_jupiter_bigtts",
        ),
        worker_provider=ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model="doubao-1-5-vision-pro-32k-250115",
            base_url="https://ark.cn-beijing.volces.com/api/v3",
        ),
    )
    store.save(cfg)
    loaded = store.load()
    assert loaded.live_provider.kind == ProviderKind.DOUBAO
    assert loaded.live_provider.app_id == "app-888"
    assert loaded.live_provider.speaker == "zh_female_vv_jupiter_bigtts"
    client = RealtimeSessionFactory.make_provider(loaded.live_provider)
    assert client.supports_native_vision is False


def test_desktop_voice_intent_router_screen_inspection_queries() -> None:
    from skyharness_win.worker.intent_router import DesktopVoiceIntentRouter

    for query in ("我现在电脑上有什么东西？", "屏幕上写了什么", "当前窗口显示的是什么"):
        routed = DesktopVoiceIntentRouter.route(query)
        assert routed.kind == "dispatchWorker"
        assert routed.text == query

    greeting = DesktopVoiceIntentRouter.route("早上好")
    assert greeting.kind == "none"


@pytest.mark.asyncio
async def test_worker_task_runner_immediate_stop_on_ambiguous_command() -> None:
    class AmbiguousCommandProvider:
        endpoint = ProviderEndpointConfig(ProviderKind.DOUBAO, "mock-seed")

        def __init__(self) -> None:
            self.observations: list[WorkerObservation] = []

        async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
            self.observations.append(observation)
            return WorkerStepResult(
                thought="用户只说帮我打开，未指定应用",
                action=None,
                is_completed=False,
                summary="你想打开哪个软件？",
            )

    runner = WorkerTaskRunner()
    provider = AmbiguousCommandProvider()
    executed: list[ControlAction] = []
    geom = DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080))

    async def _observe() -> WorkerSnapshotBundle:
        return WorkerSnapshotBundle(None, None, geom, desktop_context="Open Apps: 抖音, Safari")

    async def _ctx(node: UIElementNode | None, intent: str) -> SafetyEvaluationContext:
        return SafetyEvaluationContext(mode=OperatingMode.ACT, target_element=node, spoken_intent=intent)

    async def _confirm(_a: ControlAction, _r: str, _c: HighRiskCategory) -> bool:
        return False

    async def _show(_item: AnnotationItem) -> None:
        pass

    async def _exec(action: ControlAction, _g: DisplayGeometry, _u: WindowSnapshot | None) -> None:
        executed.append(action)

    async def _progress(_u: object) -> None:
        pass

    env = WorkerEnvironment(_observe, _ctx, _confirm, _show, _exec, _progress)
    outcome = await runner.run_task("帮我打开", provider, env, max_steps=5)
    assert outcome.kind == "completed"
    assert outcome.steps_executed == 0
    assert outcome.summary == "你想打开哪个软件？"
    assert len(provider.observations) == 1
    assert provider.observations[0].desktop_context == "Open Apps: 抖音, Safari"
    assert executed == []


def test_worker_build_user_prompt_embeds_desktop_context() -> None:
    obs = WorkerObservation(
        goal="我现在电脑上有什么东西？",
        step_index=1,
        screenshot_jpeg=None,
        display_geometry=DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080)),
        uia_snapshot=None,
        desktop_context="Open Apps: 抖音, Safari",
    )
    prompt = WorkerResponseParser.build_user_prompt(obs)
    assert "Desktop Context:" in prompt
    assert "Open Apps: 抖音, Safari" in prompt


def test_doubao_start_session_screen_guard_and_chat_tts_text_framing() -> None:
    from skyharness_win.live.doubao_realtime import (
        DoubaoBinaryProtocol,
        DoubaoEventCode,
        DoubaoRealtimeClient,
    )

    payload_bytes = DoubaoRealtimeClient().build_start_session_payload("test")
    payload_text = payload_bytes.decode("utf-8")
    assert "绝对禁止" in payload_text
    assert "我看不到你的屏幕" in payload_text

    parsed = json.loads(payload_text)
    system_role = parsed["dialog"]["system_role"]
    assert "test" in system_role
    assert "绝对禁止" in system_role
    assert "我看不到你的屏幕" in system_role

    assert DoubaoEventCode.CHAT_TTS_TEXT == 500
    tts_body = '{"start":true,"end":false,"content":"当前屏幕打开了抖音和 Safari。"}'.encode("utf-8")
    tts_frame = DoubaoBinaryProtocol.encode_client_full_request(
        DoubaoEventCode.CHAT_TTS_TEXT,
        session_id="sess-win-tts-500",
        payload_bytes=tts_body,
    )
    decoded = DoubaoBinaryProtocol.decode_server_frame(tts_frame)
    assert decoded is not None
    assert decoded.message_type == DoubaoBinaryProtocol.MSG_CLIENT_FULL
    assert decoded.event_code == 500
    assert decoded.event_code == DoubaoEventCode.CHAT_TTS_TEXT
    assert decoded.session_or_connect_id == "sess-win-tts-500"
    assert decoded.payload == tts_body

    decoded_obj = json.loads(decoded.payload.decode("utf-8"))
    assert decoded_obj == {
        "start": True,
        "end": False,
        "content": "当前屏幕打开了抖音和 Safari。",
    }


# MARK: - Regression tests for the 00:11–00:17 live freeze (#14)


class _FakeWebSocket:
    def __init__(self) -> None:
        self.sent: list[bytes] = []
        self.closed = 0

    async def send(self, data: bytes) -> None:
        self.sent.append(data)

    async def close(self) -> None:
        self.closed += 1


class _FakeAudio:
    def __init__(self) -> None:
        self.flush_count = 0
        self.enqueued: list[bytes] = []

    def flush_playback(self) -> None:
        self.flush_count += 1

    def enqueue_output_pcm24k(self, pcm16_data: bytes, generation: int | None = None) -> None:
        self.enqueued.append(pcm16_data)


class _FakeSteerRunner:
    def __init__(self) -> None:
        self.steered: list[str] = []

    async def steer(self, instruction: str) -> None:
        self.steered.append(instruction)


def _make_bare_orchestrator():  # type: ignore[no-untyped-def]
    """Builds a `SkyWindowsOrchestrator` without touching sounddevice / UIA / hotkey hooks."""
    from types import SimpleNamespace

    from skyharness_win.app.orchestrator import SkyWindowsOrchestrator
    from skyharness_win.core.models import LiveSessionState
    from skyharness_win.vision.adaptive_filter import FrameRefreshSignal

    orch = object.__new__(SkyWindowsOrchestrator)
    logs: list[str] = []
    orch.callbacks = SimpleNamespace(
        on_log=logs.append,
        on_hud_update=lambda *_a: None,
        on_clear_annotations=lambda: None,
    )
    orch.config = SkyConfig()
    orch.audio = _FakeAudio()
    orch.worker_runner = _FakeSteerRunner()
    orch.frame_refresh_signal = FrameRefreshSignal()
    orch.trace_recorder = None
    orch.is_live_active = True
    orch.is_worker_running = False
    orch._state = LiveSessionState.LISTENING
    orch._pending_confirm_future = None
    orch._suppress_live_output = False
    orch._pending_ai_transcript = ""
    orch._last_voice_activity = 0.0
    return orch, logs


@pytest.mark.asyncio
async def test_orchestrator_barge_in_and_steer_preserve_blind_reply_suppression_while_worker_runs() -> None:
    from types import SimpleNamespace

    from skyharness_win.core.models import RealtimeSessionEvent

    orch, _logs = _make_bare_orchestrator()
    audio: _FakeAudio = orch.audio
    runner: _FakeSteerRunner = orch.worker_runner
    doubao_like_client = SimpleNamespace(supports_native_vision=False)

    # Worker running + suppression active: barge-in (`interrupted`) must NOT re-enable blind replies.
    orch.is_worker_running = True
    orch._suppress_live_output = True
    await orch._handle_live_event(RealtimeSessionEvent(kind="interrupted"), doubao_like_client)
    assert orch._suppress_live_output is True
    assert orch._suppress_live_model_output is True
    assert audio.flush_count == 1

    # While suppressed, Doubao's blind audio + transcript chunks are dropped.
    await orch._handle_live_event(
        RealtimeSessionEvent(kind="audioOutputPCM", audio_pcm=b"\x01\x02\x03\x04"), doubao_like_client
    )
    await orch._handle_live_event(
        RealtimeSessionEvent(kind="outputTranscript", text="《间谍教室 第二季》", is_final=False),
        doubao_like_client,
    )
    assert audio.enqueued == []
    assert orch._pending_ai_transcript == ""

    # Even if suppression was somehow lost, a mid-task steer re-enables it and flushes playback.
    orch._suppress_live_output = False
    orch._pending_ai_transcript = "半句盲答"
    await orch._handle_live_event(
        RealtimeSessionEvent(kind="inputTranscript", text="日本新番，日本新番。", is_final=True),
        doubao_like_client,
    )
    assert runner.steered == ["日本新番，日本新番。"]
    assert orch._suppress_live_output is True
    assert orch._pending_ai_transcript == ""
    assert audio.flush_count == 2

    # Once the Worker is idle, barge-in resets suppression so normal chat resumes.
    orch.is_worker_running = False
    await orch._handle_live_event(RealtimeSessionEvent(kind="interrupted"), doubao_like_client)
    assert orch._suppress_live_output is False
    assert audio.flush_count == 3

    await orch._handle_live_event(
        RealtimeSessionEvent(kind="audioOutputPCM", audio_pcm=b"\x05\x06"), doubao_like_client
    )
    assert audio.enqueued == [b"\x05\x06"]


@pytest.mark.asyncio
async def test_doubao_reconnect_never_cancels_own_receive_task_and_backs_off() -> None:
    from skyharness_win.core.models import RealtimeSessionEvent
    from skyharness_win.live.doubao_realtime import (
        DoubaoBinaryProtocol,
        DoubaoDecodedFrame,
        DoubaoEventCode,
        DoubaoRealtimeClient,
    )

    client = DoubaoRealtimeClient(
        backoff_policy=ReconnectBackoffPolicy(max_attempts=4, base_delay_seconds=0.0, max_delay_seconds=0.0)
    )
    old_ws = _FakeWebSocket()
    client._ws = old_ws
    client._session_ready = True
    handshake_calls: list[bool] = []

    async def _fake_handshake() -> None:
        current = asyncio.current_task()
        assert current is not None
        # The reconnect must run inside the receive task without having cancelled it.
        handshake_calls.append(current.cancelling() == 0 if hasattr(current, "cancelling") else True)
        if len(handshake_calls) == 1:
            raise RuntimeError("Network temporarily unreachable")
        client._ws = _FakeWebSocket()
        client._session_ready = True

    client._open_socket_and_handshake = _fake_handshake  # type: ignore[method-assign]

    async def _receive_loop_like() -> None:
        await client._attempt_reconnect("Session closed (DialogAudioIdleTimeoutError)")

    task = asyncio.create_task(_receive_loop_like())
    client._recv_task = task
    await asyncio.wait_for(task, timeout=2.0)

    assert not task.cancelled()
    assert task.exception() is None
    assert client._recv_task is task  # `_close_socket_only` must not cancel/clear the receive task
    assert old_ws.closed == 1
    assert handshake_calls == [True, True]
    # A successful handshake alone must NOT reset the counter (only real dialog frames do).
    assert client._consecutive_reconnects == 2

    events: list[RealtimeSessionEvent] = []
    while not client._queue.empty():
        item = client._queue.get_nowait()
        if item is not None:
            events.append(item)
    assert [e.attempt for e in events if e.kind == "reconnecting"] == [1, 2]
    assert not any(e.kind == "disconnected" for e in events)

    # Real downstream dialog frames reset the backoff counter.
    await client._handle_frame(
        DoubaoDecodedFrame(
            message_type=DoubaoBinaryProtocol.MSG_SERVER_FULL,
            event_code=DoubaoEventCode.CHAT_RESPONSE,
            payload='{"content":"好的"}'.encode("utf-8"),
        )
    )
    assert client._consecutive_reconnects == 0


@pytest.mark.asyncio
async def test_doubao_direct_tts_guard_survives_trailing_prior_turn_end_frames() -> None:
    from skyharness_win.live.doubao_realtime import (
        DoubaoBinaryProtocol,
        DoubaoDecodedFrame,
        DoubaoEventCode,
        DoubaoRealtimeClient,
    )

    def _frame(event: int, payload: bytes = b"{}") -> DoubaoDecodedFrame:
        return DoubaoDecodedFrame(
            message_type=DoubaoBinaryProtocol.MSG_SERVER_FULL,
            event_code=event,
            payload=payload,
        )

    def _drain(c: DoubaoRealtimeClient) -> list[tuple[str, str | None]]:
        out: list[tuple[str, str | None]] = []
        while not c._queue.empty():
            item = c._queue.get_nowait()
            if item is not None:
                out.append((item.kind, item.text))
        return out

    client = DoubaoRealtimeClient()
    ws = _FakeWebSocket()
    client._ws = ws
    client._session_ready = True
    client._server_tts_in_progress = True  # a prior (blind) LLM turn is still speaking

    spoken = "已经帮你打开谷歌啦。"
    await client.speak_assistant_text(spoken)

    # ChatTTSText (500) start + end frames
    assert len(ws.sent) == 2
    start_frame = DoubaoBinaryProtocol.decode_server_frame(ws.sent[0])
    end_frame = DoubaoBinaryProtocol.decode_server_frame(ws.sent[1])
    assert start_frame is not None and end_frame is not None
    assert start_frame.event_code == DoubaoEventCode.CHAT_TTS_TEXT
    assert end_frame.event_code == DoubaoEventCode.CHAT_TTS_TEXT
    assert json.loads(start_frame.payload) == {"start": True, "end": False, "content": spoken}
    assert json.loads(end_frame.payload) == {"start": False, "end": True, "content": ""}
    assert _drain(client) == [("outputTranscript", spoken)]
    assert client._last_direct_tts_text == spoken

    # Trailing prior-turn CHAT_ENDED (559) + TTS_ENDED (359) must NOT wipe the direct-TTS guard.
    await client._handle_frame(_frame(DoubaoEventCode.CHAT_ENDED))
    await client._handle_frame(_frame(DoubaoEventCode.TTS_ENDED))
    assert client._last_direct_tts_text == spoken

    # Server echo of the direct text is deduplicated (no duplicate subtitle).
    await client._handle_frame(
        _frame(DoubaoEventCode.CHAT_RESPONSE, json.dumps({"content": "已经帮你打开谷歌啦"}, ensure_ascii=False).encode("utf-8"))
    )
    assert [k for k, _ in _drain(client)] == ["turnCompleted", "turnCompleted"]

    # Our ChatTTSText sentence starts, then ends -> guard is released.
    await client._handle_frame(
        _frame(
            DoubaoEventCode.TTS_SENTENCE_START,
            json.dumps({"tts_type": "chat_tts_text", "text": spoken}, ensure_ascii=False).encode("utf-8"),
        )
    )
    assert client._last_direct_tts_text == spoken
    await client._handle_frame(_frame(DoubaoEventCode.TTS_ENDED))
    assert client._last_direct_tts_text == ""

    # Subsequent unrelated LLM replies flow through normally again.
    _drain(client)
    await client._handle_frame(
        _frame(DoubaoEventCode.CHAT_RESPONSE, json.dumps({"content": "还有什么需要吗？"}, ensure_ascii=False).encode("utf-8"))
    )
    assert _drain(client) == [("outputTranscript", "还有什么需要吗？")]


def test_windows_chinese_app_alias_resolution() -> None:
    from skyharness_win.control.win32_input import Win32InputExecutor

    assert Win32InputExecutor.resolve_app_target("谷歌") == "chrome"
    assert Win32InputExecutor.resolve_app_target(" 谷歌浏览器 ") == "chrome"
    assert Win32InputExecutor.resolve_app_target("邮件") == "outlookmail:"
    assert Win32InputExecutor.resolve_app_target("设置") == "ms-settings:"
    assert Win32InputExecutor.resolve_app_target("Edge") == "msedge"
    assert Win32InputExecutor.resolve_app_target("Notion") == "Notion"


