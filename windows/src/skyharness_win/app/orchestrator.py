from __future__ import annotations

import asyncio
import json
import time
from collections.abc import Callable
from dataclasses import dataclass

from ..control.interrupts import GlobalInterruptAndHotkeyMonitor, SafetyInterruptCoordinator
from ..control.uia_inspector import UIAutomationInspector, get_foreground_process_info
from ..control.win32_input import Win32InputExecutor
from ..core.config import (
    DEFAULT_DOUBAO_ARK_BASE_URL,
    DEFAULT_DOUBAO_ARK_MODEL,
    DEFAULT_DOUBAO_REALTIME_URL,
    DEFAULT_DOUBAO_SPEAKER,
    DOUBAO_SPEECH_ACCOUNT,
    DOUBAO_SPEECH_ENV_VAR,
    ConfigStore,
    KeyringCredentialStore,
    ProviderEndpointConfig,
    ProviderKind,
    SkyConfig,
)
from ..core.geometry import DisplayGeometry, NormalizedPoint, NormalizedRect, ScreenRect
from ..core.i18n import AppLanguage, L10n, ResolvedLanguage, VoiceLanguagePreference
from ..core.models import (
    AnnotationItem,
    AnnotationStyle,
    AudioMonitoringMode,
    ControlAction,
    LiveSessionState,
    OperatingMode,
    RealtimeSessionEvent,
    RealtimeToolCall,
    RealtimeToolResponse,
    UIElementNode,
    VoiceTriggerMode,
    WindowSnapshot,
)
from ..core.safety import HighRiskCategory, SafetyEvaluationContext, SafetyPolicyEngine
from ..live.audio_pipeline import VoiceAudioPipeline
from ..live.doubao_realtime import DoubaoBinaryProtocol, DoubaoRealtimeClient, RealtimeSessionFactory
from ..live.gemini_live import GeminiLiveClient
from ..trace.recorder import TraceRecorder
from ..vision.adaptive_filter import FrameRefreshSignal
from ..vision.capture import ScreenCaptureService
from ..worker.dispatcher import FastPathToolDispatcher
from ..worker.intent_router import DesktopVoiceIntentRouter
from ..worker.providers import WorkerProviderFactory
from ..worker.runner import WorkerEnvironment, WorkerSnapshotBundle, WorkerTaskRunner


@dataclass
class UIEventCallbacks:
    on_log: Callable[[str], None]
    on_hud_update: Callable[[LiveSessionState, OperatingMode, bool, str, bool], None]
    on_show_annotation: Callable[[AnnotationItem], None]
    on_clear_annotations: Callable[[], None]
    on_capture_summary: Callable[[str], None]
    on_uia_summary: Callable[[str], None]
    on_traces_changed: Callable[[], None]
    on_overlay_geometry: Callable[[DisplayGeometry], None] | None = None
    on_audio_level: Callable[[float], None] | None = None
    on_error_banner: Callable[[str | None], None] | None = None


class SkyWindowsOrchestrator:
    """Async controller bridging Gemini Live, Audio, Privacy Screen Capture, Windows UIA,
    Win32 SendInput, Safety Policy, Background Worker, and Trace Recording."""

    IDLE_AUTO_SLEEP_SECONDS: float = 180.0
    IDLE_WATCHDOG_INTERVAL_SECONDS: float = 15.0

    def __init__(self, loop: asyncio.AbstractEventLoop, callbacks: UIEventCallbacks) -> None:
        self.loop = loop
        self.callbacks = callbacks
        self.config_store = ConfigStore()
        self.config = self.config_store.load()
        self.credentials = KeyringCredentialStore()
        self.capture_service = ScreenCaptureService()
        self.frame_refresh_signal = FrameRefreshSignal()
        self.uia_inspector = UIAutomationInspector()
        self.safety = SafetyPolicyEngine()
        self.audio = VoiceAudioPipeline(monitoring_mode=self.config.audio_monitoring_mode)
        self.audio.set_on_playback_idle(
            lambda: self.loop.call_soon_threadsafe(self._on_audio_playback_idle)
        )
        self.audio.set_on_audio_level(
            lambda lvl: self.callbacks.on_audio_level and self.callbacks.on_audio_level(lvl)
        )
        self.worker_runner = WorkerTaskRunner(safety_policy=self.safety)

        self.interrupt_coordinator = SafetyInterruptCoordinator(
            double_esc_interval_ms=self.config.double_esc_interval_ms,
            takeover_threshold_px=self.config.takeover_move_threshold_px,
        )
        self.input_executor = Win32InputExecutor(on_synthetic_move=self.interrupt_coordinator.record_synthetic_move)
        self.hotkey_monitor = GlobalInterruptAndHotkeyMonitor(
            coordinator=self.interrupt_coordinator,
            loop=loop,
            on_toggle_session=lambda: asyncio.create_task(self.toggle_live_session()),
            on_push_to_talk=lambda pressed: asyncio.create_task(self.handle_push_to_talk(pressed)),
            on_emergency_stop=lambda: asyncio.create_task(self.trigger_emergency_stop("Double-Esc hotkey")),
            on_human_takeover=lambda: asyncio.create_task(self.trigger_human_takeover()),
        )

        self.is_live_active = False
        self.is_worker_running = False
        self.emergency_stopped = False
        self.human_takeover_active = False
        self._state = LiveSessionState.IDLE
        self._live_client: GeminiLiveClient | DoubaoRealtimeClient | None = None
        self._live_task: asyncio.Task[None] | None = None
        self._audio_send_task: asyncio.Task[None] | None = None
        self._audio_queue: asyncio.Queue[bytes] | None = None
        self._video_task: asyncio.Task[None] | None = None
        self._worker_task: asyncio.Task[None] | None = None
        self._idle_watchdog_task: asyncio.Task[None] | None = None
        self._pending_confirm_future: asyncio.Future[bool] | None = None
        self._suppress_live_output: bool = False
        self._pending_ai_transcript: str = ""
        self._last_voice_activity: float = time.monotonic()
        self._latest_geometry = DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080), 1.0)
        self._virtual_desktop = ScreenRect(0, 0, 1920, 1080)

        self.trace_recorder: TraceRecorder | None = None
        if self.config.trace_enabled:
            self.trace_recorder = TraceRecorder(TraceRecorder.default_base_directory())
            self.trace_recorder.record("sessionStarted", "SkyHarness Windows session started")

    @property
    def _suppress_live_model_output(self) -> bool:
        return self._suppress_live_output

    @_suppress_live_model_output.setter
    def _suppress_live_model_output(self, value: bool) -> None:
        self._suppress_live_output = bool(value)

    @property
    def audio_pipeline(self) -> VoiceAudioPipeline:
        return self.audio

    @property
    def resolved_language(self) -> ResolvedLanguage:
        return self.config.app_language.resolved()

    def t(self, key: str) -> str:
        return L10n.text(key, self.resolved_language)

    def set_app_language(self, lang: AppLanguage) -> None:
        self.config.app_language = lang
        self.save_config()
        if not self.is_live_active and not self.emergency_stopped and not self.human_takeover_active:
            self._update_hud(LiveSessionState.IDLE, self.t("hud_ready"))

    def set_voice_language_preference(self, pref: VoiceLanguagePreference) -> None:
        self.config.voice_language_preference = pref
        self.save_config()

    def start_monitors(self) -> None:
        started = self.hotkey_monitor.start()
        self.callbacks.on_log(
            "Global hotkeys active (Ctrl+Space toggle, Right Alt PTT, Double-Esc stop)."
            if started
            else "pynput unavailable; global hotkeys disabled (UI buttons still work)."
        )

    def stop_monitors(self) -> None:
        self.hotkey_monitor.stop()

    def _mark_voice_activity(self) -> None:
        self._last_voice_activity = time.monotonic()

    def _is_excluded_process(self, process_name: str | None) -> bool:
        if not process_name:
            return False
        low = process_name.strip().lower()
        if not low:
            return False
        stem = low[:-4] if low.endswith(".exe") else low
        for raw in self.config.privacy.excluded_processes:
            ex = raw.strip().lower()
            if not ex:
                continue
            ex_stem = ex[:-4] if ex.endswith(".exe") else ex
            if low == ex or stem == ex_stem:
                return True
        return False

    @classmethod
    def _collect_non_password_uia_labels(cls, root: UIElementNode | None, limit: int = 15) -> list[str]:
        if root is None or limit <= 0:
            return []
        labels: list[str] = []
        seen: set[str] = set()

        def _visit(node: UIElementNode) -> None:
            if len(labels) >= limit or node.is_password:
                return
            name = (node.name or "").strip()
            val = (node.value_preview or "").strip()
            auto_id = (node.automation_id or "").strip()
            raw_label = ""
            if name and val and val != name:
                raw_label = f"{name}: {val}"
            elif name:
                raw_label = name
            elif val:
                raw_label = val
            elif auto_id:
                raw_label = auto_id
            cleaned = " ".join(raw_label.split())
            if cleaned:
                if len(cleaned) > 60:
                    cleaned = cleaned[:60] + "…"
                if cleaned not in seen:
                    seen.add(cleaned)
                    labels.append(cleaned)
            for child in node.children:
                if len(labels) >= limit:
                    return
                _visit(child)

        _visit(root)
        return labels

    def _build_live_desktop_digest(
        self,
        uia_snapshot: WindowSnapshot | None = None,
        *,
        capture_if_missing: bool = True,
    ) -> str:
        _, fg_proc = get_foreground_process_info()
        if self._is_excluded_process(fg_proc):
            return "前台窗口受隐私保护已屏蔽 (Protected foreground window masked)"

        snap = uia_snapshot
        if snap is None and capture_if_missing:
            snap = self.uia_inspector.capture_frontmost_window(self._latest_geometry)

        if snap is not None and (
            self._is_excluded_process(snap.process_name) or self._is_excluded_process(snap.app_name)
        ):
            return "前台窗口受隐私保护已屏蔽 (Protected foreground window masked)"

        parts: list[str] = []
        if snap is not None:
            proc_tag = snap.process_name or fg_proc
            app_desc = (
                f"{snap.app_name} ({proc_tag})"
                if proc_tag and proc_tag.lower() != snap.app_name.lower()
                else snap.app_name
            )
            title = (snap.window_title or "").strip() or "Untitled"
            parts.append(f"前台窗口: {app_desc} — {title}")
            labels = self._collect_non_password_uia_labels(snap.root, limit=15)
            if labels:
                parts.append("可见控件: " + " | ".join(labels))
        elif fg_proc:
            parts.append(f"前台进程: {fg_proc}")

        return "\n".join(parts) if parts else "当前未获取到活动窗口控件摘要 (No foreground UIA snapshot available)"

    def _build_enriched_system_instruction(
        self,
        uia_snapshot: WindowSnapshot | None = None,
        *,
        desktop_digest: str | None = None,
    ) -> str:
        base = GeminiLiveClient.default_system_instruction(
            self.config.operating_mode,
            ui_language=self.resolved_language,
            voice_preference=self.config.voice_language_preference,
        )
        digest = (
            desktop_digest
            if desktop_digest is not None
            else self._build_live_desktop_digest(uia_snapshot)
        )
        return f"{base}\n[实时桌面窗口快照]\n{digest}"

    async def _idle_watchdog_loop(self) -> None:
        try:
            while self.is_live_active:
                await asyncio.sleep(self.IDLE_WATCHDOG_INTERVAL_SECONDS)
                if not self.is_live_active:
                    return
                if (
                    (time.monotonic() - self._last_voice_activity) >= self.IDLE_AUTO_SLEEP_SECONDS
                    and not self.is_worker_running
                    and self._pending_confirm_future is None
                ):
                    self.callbacks.on_log("Voice auto-paused after 3 minutes of inactivity.")
                    await self.stop_live_session()
                    return
        except asyncio.CancelledError:
            return

    # MARK: - Live Session

    async def toggle_live_session(self) -> None:
        if self.is_live_active:
            await self.stop_live_session()
        else:
            await self.start_live_session()

    async def start_live_session(self) -> None:
        if self.is_live_active:
            return
        self.emergency_stopped = False
        self.human_takeover_active = False
        self._suppress_live_output = False
        self._pending_ai_transcript = ""
        self._mark_voice_activity()
        self.is_live_active = True
        self._update_hud(LiveSessionState.CONNECTING, self.t("hud_connecting"))

        client = RealtimeSessionFactory.make_provider(self.config.live_provider, self.credentials)
        self._live_client = client

        if self._idle_watchdog_task:
            self._idle_watchdog_task.cancel()
        self._idle_watchdog_task = asyncio.create_task(self._idle_watchdog_loop())

        async def _run() -> None:
            try:
                instruction = await asyncio.to_thread(self._build_enriched_system_instruction)
                await client.connect(instruction)
                self._mark_voice_activity()

                initially_muted = self.config.voice_trigger_mode == VoiceTriggerMode.PUSH_TO_TALK
                audio_q: asyncio.Queue[bytes] = asyncio.Queue(maxsize=24)
                self._audio_queue = audio_q

                def _enqueue_pcm(chunk: bytes) -> None:
                    def _put_nowait() -> None:
                        if audio_q.full():
                            try:
                                audio_q.get_nowait()
                            except asyncio.QueueEmpty:
                                pass
                        try:
                            audio_q.put_nowait(chunk)
                        except asyncio.QueueFull:
                            pass

                    self.loop.call_soon_threadsafe(_put_nowait)

                async def _audio_sender() -> None:
                    while True:
                        chunk = await audio_q.get()
                        await client.send_audio_pcm(chunk)

                self._audio_send_task = asyncio.create_task(_audio_sender())
                self.audio.start(
                    on_input_pcm16=_enqueue_pcm,
                    initially_muted=initially_muted,
                )
                if client.supports_native_vision:
                    self._video_task = asyncio.create_task(self._video_loop(client))
                self._update_hud(
                    LiveSessionState.LISTENING,
                    self.t("hud_listening_ptt") if initially_muted else self.t("hud_listening"),
                )
                self.callbacks.on_log(f"{self.config.live_provider.kind.display_name} live connected.")

                async for event in client.events():
                    await self._handle_live_event(event, client)
            except asyncio.CancelledError:
                return
            except Exception as exc:
                self.callbacks.on_log(f"Live session error: {exc}")
                if self.callbacks.on_error_banner:
                    self.callbacks.on_error_banner(str(exc))
                if self.trace_recorder:
                    self.trace_recorder.record("error", str(exc))
                self._update_hud(LiveSessionState.IDLE, f"Error: {exc}")
                await self.stop_live_session()

        self._live_task = asyncio.create_task(_run())

    async def stop_live_session(self) -> None:
        self._suppress_live_output = False
        self._pending_ai_transcript = ""
        current = asyncio.current_task()
        if self._idle_watchdog_task:
            if self._idle_watchdog_task is not current:
                self._idle_watchdog_task.cancel()
            self._idle_watchdog_task = None
        if self._audio_send_task:
            self._audio_send_task.cancel()
            self._audio_send_task = None
        self._audio_queue = None
        if self._video_task:
            self._video_task.cancel()
            self._video_task = None
        if self._live_task:
            if self._live_task is not current:
                self._live_task.cancel()
            self._live_task = None
        self.audio.stop()
        if self._live_client:
            await self._live_client.disconnect()
            self._live_client = None
        was_active = self.is_live_active
        self.is_live_active = False
        if not self.emergency_stopped and not self.human_takeover_active:
            self._update_hud(LiveSessionState.IDLE, self.t("hud_ready"))
        if was_active and self.trace_recorder:
            self.trace_recorder.record("sessionEnded", "Live session stopped")
            self.callbacks.on_traces_changed()

    def save_config(self) -> None:
        try:
            self.config_store.save(self.config)
        except Exception as exc:
            self.callbacks.on_log(f"Config save failed: {exc}")

    def reset_config(self) -> None:
        self.config_store.reset()
        self.config = SkyConfig()
        self.audio.set_monitoring_mode(self.config.audio_monitoring_mode)
        self.callbacks.on_log("Configuration reset to defaults.")

    def set_audio_monitoring_mode(self, mode: AudioMonitoringMode) -> None:
        self.config.audio_monitoring_mode = mode
        self.audio.set_monitoring_mode(mode)
        self.save_config()
        self.callbacks.on_log(f"Audio monitoring mode -> {mode.value}")

    def _on_audio_playback_idle(self) -> None:
        if self.is_live_active and self._state == LiveSessionState.SPEAKING:
            subtitle = (
                self.t("hud_listening_ptt")
                if self.config.voice_trigger_mode == VoiceTriggerMode.PUSH_TO_TALK
                else self.t("hud_listening")
            )
            self._update_hud(LiveSessionState.LISTENING, subtitle)

    async def _video_loop(self, client: GeminiLiveClient | DoubaoRealtimeClient) -> None:
        async for frame in self.capture_service.frame_stream(
            self.config.privacy,
            fps=1.0,
            max_dimension=1024,
            change_threshold=self.config.frame_diff_threshold,
            idle_heartbeat_seconds=self.config.idle_heartbeat_seconds,
            refresh_signal=self.frame_refresh_signal,
        ):
            geom = frame.metadata.display_geometry
            if geom != self._latest_geometry:
                self._latest_geometry = geom
                if self.callbacks.on_overlay_geometry:
                    self.callbacks.on_overlay_geometry(geom)
            await client.send_video_frame_jpeg(frame.jpeg_bytes)

    async def handle_push_to_talk(self, pressed: bool) -> None:
        if not self.is_live_active or self.config.voice_trigger_mode != VoiceTriggerMode.PUSH_TO_TALK:
            return
        self._mark_voice_activity()
        self.audio.set_input_muted(not pressed)
        if pressed:
            await self.frame_refresh_signal.request_immediate_frame()
        self._update_hud(
            LiveSessionState.LISTENING,
            self.t("hud_speaking_ptt") if pressed else self.t("hud_listening_ptt"),
        )
        if self._live_client:
            await self._live_client.send_activity_signal(active=pressed)

    async def _handle_live_event(
        self, event: RealtimeSessionEvent, client: GeminiLiveClient | DoubaoRealtimeClient
    ) -> None:
        if event.kind == "connected":
            self._update_hud(LiveSessionState.LISTENING, "Connected — listening...")
            await self.frame_refresh_signal.request_immediate_frame()
        elif event.kind == "reconnecting":
            attempt = event.attempt or 1
            delay = int(event.delay_seconds or 1)
            self._update_hud(LiveSessionState.RECONNECTING, f"Reconnecting (#{attempt}) in {delay}s...")
            self.callbacks.on_log(f"Gemini Live reconnecting (attempt {attempt}, backoff {delay}s)...")
        elif event.kind == "sessionResumptionHandleUpdated":
            self.callbacks.on_log("Updated Gemini Live session resumption handle.")
        elif event.kind == "serverGoAway":
            self.callbacks.on_log("Gemini Live server goAway received; preparing seamless reconnect.")
        elif event.kind == "audioOutputPCM" and event.audio_pcm:
            if self._suppress_live_output:
                return
            self._mark_voice_activity()
            self._update_hud(LiveSessionState.SPEAKING, "Speaking...")
            self.audio.enqueue_output_pcm24k(event.audio_pcm)
        elif event.kind == "inputTranscript" and event.text:
            self._mark_voice_activity()
            self._update_hud(LiveSessionState.LISTENING, f"You: {event.text}")
            await self.frame_refresh_signal.request_immediate_frame()
            if event.is_final:
                if self.trace_recorder:
                    self.trace_recorder.record("transcript", f"User: {event.text}")
                if not client.supports_native_vision:
                    await self._route_spoken_intent(event.text, client)
        elif event.kind == "outputTranscript" and event.text:
            if self._suppress_live_output:
                return
            self._mark_voice_activity()
            self._pending_ai_transcript = "" if event.is_final else event.text
            self._update_hud(LiveSessionState.SPEAKING, event.text)
            if event.is_final and self.trace_recorder:
                self.trace_recorder.record("transcript", f"AI: {event.text}")
        elif event.kind == "interrupted":
            if not self.is_worker_running:
                self._suppress_live_output = False
                self._pending_ai_transcript = ""
            self._mark_voice_activity()
            self.audio.flush_playback()
            self._update_hud(LiveSessionState.LISTENING, self.t("hud_interrupted"))
            await self.frame_refresh_signal.request_immediate_frame()
            self.callbacks.on_log("Voice barge-in detected; flushed audio playback.")
        elif event.kind == "toolCallRequested" and event.tool_call:
            self._mark_voice_activity()
            await self._handle_tool_call(event.tool_call, client)
        elif event.kind == "error" and event.text:
            self.callbacks.on_log(f"Live error: {event.text}")
            if self.trace_recorder:
                self.trace_recorder.record("error", event.text)

    async def _route_spoken_intent(
        self, utterance: str, client: GeminiLiveClient | DoubaoRealtimeClient
    ) -> None:
        intent = DesktopVoiceIntentRouter.route(
            utterance,
            is_awaiting_confirmation=self._pending_confirm_future is not None,
            is_worker_running=self.is_worker_running,
        )
        if intent.kind == "confirm" and intent.approved is not None:
            self.resolve_confirmation(intent.approved)
        elif intent.kind == "cancelWorker":
            await self.cancel_worker_task()
        elif intent.kind == "steerWorker" and intent.text:
            self._suppress_live_output = True
            self._pending_ai_transcript = ""
            self.audio.flush_playback()
            await self.worker_runner.steer(intent.text)
        elif intent.kind == "dispatchWorker" and intent.text:
            self._suppress_live_output = True
            self._pending_ai_transcript = ""
            self.audio.flush_playback()
            await self.start_worker_task(intent.text, notify_client=client)

    async def _handle_tool_call(
        self, call: RealtimeToolCall, client: GeminiLiveClient | DoubaoRealtimeClient
    ) -> None:
        self.callbacks.on_log(f"Live tool call: {call.name}")
        try:
            cmd = FastPathToolDispatcher.parse(call)
            if cmd.kind == "controlAction" and cmd.action is not None:
                self._update_hud(LiveSessionState.EXECUTING_FAST_ACTION, f"Action: {call.name}")
                out_json = await self._execute_fast_action(cmd.action, intent=call.name)
                await client.send_tool_response(RealtimeToolResponse(call.id, call.name, out_json))
                if self.is_live_active:
                    self._update_hud(LiveSessionState.LISTENING, "Listening...")
            elif cmd.kind == "dispatchTask" and cmd.text:
                await self.start_worker_task(cmd.text, notify_client=client)
                await client.send_tool_response(
                    RealtimeToolResponse(call.id, call.name, json.dumps({"status": "dispatched", "goal": cmd.text}))
                )
            elif cmd.kind == "steerTask" and cmd.text:
                await self.worker_runner.steer(cmd.text)
                await client.send_tool_response(RealtimeToolResponse(call.id, call.name, '{"status":"steered"}'))
            elif cmd.kind == "cancelTask":
                await self.cancel_worker_task()
                await client.send_tool_response(RealtimeToolResponse(call.id, call.name, '{"status":"cancelled"}'))
            elif cmd.kind == "confirmPendingAction" and cmd.approved is not None:
                self.resolve_confirmation(cmd.approved)
                await client.send_tool_response(
                    RealtimeToolResponse(call.id, call.name, json.dumps({"confirmed": cmd.approved}))
                )
        except Exception as exc:
            await client.send_tool_response(
                RealtimeToolResponse(call.id, call.name, json.dumps({"error": str(exc)}), is_error=True)
            )

    async def _execute_fast_action(self, action: ControlAction, intent: str) -> str:
        if action.kind == "clearAnnotations":
            self.callbacks.on_clear_annotations()
            return '{"status":"cleared"}'
        if action.kind == "annotate" and action.annotation is not None:
            self.callbacks.on_show_annotation(action.annotation)
            if self.trace_recorder:
                self.trace_recorder.record("annotationShown", action.annotation.label or "Annotation")
            return '{"status":"annotated"}'

        _, proc_name = get_foreground_process_info()
        focused = await asyncio.to_thread(self.uia_inspector.focused_element, self._latest_geometry)
        ctx = SafetyEvaluationContext(
            mode=self.config.operating_mode,
            dry_run=self.config.dry_run,
            emergency_stopped=self.emergency_stopped,
            human_takeover_active=self.human_takeover_active,
            focused_element=focused,
            active_process_name=proc_name,
            spoken_intent=intent,
        )
        decision = self.safety.evaluate(action, ctx)
        if self.trace_recorder:
            self.trace_recorder.record("safetyDecision", f"FastPath {decision.verdict}")

        if decision.verdict == "block":
            return json.dumps({"status": "blocked", "reason": decision.reason})
        if decision.verdict == "downgradeToHighlight":
            if action.target_point:
                pt = action.target_point
                self.callbacks.on_show_annotation(
                    AnnotationItem(
                        rect=NormalizedRect(max(0.0, pt.x - 28.0), max(0.0, pt.y - 20.0), 56.0, 40.0),
                        style=AnnotationStyle.HIGHLIGHT,
                        label=action.target_hint or "Guide Cue",
                    )
                )
            return json.dumps({"status": "highlighted_only", "reason": decision.reason})
        if decision.verdict == "requireConfirmation":
            approved = await self.request_user_confirmation(
                summary=action.target_hint or action.kind,
                reason=decision.reason or "",
                category=decision.category or HighRiskCategory.MESSAGING,
                highlight_point=action.target_point,
            )
            if not approved:
                return '{"status":"denied_by_user"}'

        await self.interrupt_coordinator.set_agent_executing(True)
        try:
            self._virtual_desktop = self.capture_service.virtual_desktop_bounds()
            await self.input_executor.execute(action, self._latest_geometry, self._virtual_desktop, None)
            await self.frame_refresh_signal.request_immediate_frame()
            if self.trace_recorder:
                self.trace_recorder.record("actionExecuted", f"FastPath executed {action.kind}")
            return '{"status":"ok"}'
        except Exception as exc:
            return json.dumps({"status": "error", "message": str(exc)})
        finally:
            await self.interrupt_coordinator.set_agent_executing(False)

    # MARK: - Background Worker

    def _format_worker_spoken_outcome(
        self,
        outcome_kind: str,
        steps_executed: int,
        summary: str | None,
        reason: str | None,
    ) -> str | None:
        if outcome_kind == "cancelled":
            return None
        is_zh = (
            self.resolved_language == ResolvedLanguage.ZH_HANS
            or self.config.voice_language_preference == VoiceLanguagePreference.ZH_HANS
        )
        if outcome_kind == "completed":
            clean_summary = (summary or "").strip()
            if clean_summary:
                return clean_summary
            return "任务已完成。" if is_zh else "Task completed."
        if outcome_kind == "failed":
            clean_reason = (reason or "").strip() or ("未知错误" if is_zh else "Unknown error")
            return f"执行遇到问题：{clean_reason}" if is_zh else f"Task failed: {clean_reason}"
        if outcome_kind == "reachedMaxSteps":
            return (
                f"已执行 {steps_executed} 步，达到步数上限。"
                if is_zh
                else f"Reached the maximum of {steps_executed} steps."
            )
        return None

    async def start_worker_task(
        self, goal: str, notify_client: GeminiLiveClient | DoubaoRealtimeClient | None = None
    ) -> None:
        if self._worker_task:
            self._worker_task.cancel()
        if self.callbacks.on_error_banner:
            self.callbacks.on_error_banner(None)
        self._mark_voice_activity()
        self.is_worker_running = True
        provider = WorkerProviderFactory.make_provider(self.config.worker_provider, self.credentials)
        self._update_hud(LiveSessionState.RUNNING_WORKER_TASK, f"Worker: {goal}")

        async def _observe() -> WorkerSnapshotBundle:
            frame = await self.capture_service.capture_frame(self.config.privacy)
            self._latest_geometry = frame.metadata.display_geometry
            _, fg_proc = get_foreground_process_info()
            uia = (
                None
                if self._is_excluded_process(fg_proc)
                else await asyncio.to_thread(self.uia_inspector.capture_frontmost_window, self._latest_geometry)
            )
            desktop_digest = self._build_live_desktop_digest(uia, capture_if_missing=False)
            if self._live_client and not self._live_client.supports_native_vision:
                await self._live_client.update_system_context(
                    self._build_enriched_system_instruction(desktop_digest=desktop_digest)
                )
            if self.trace_recorder:
                f_name = self.trace_recorder.save_frame_snapshot(frame.jpeg_bytes)
                self.trace_recorder.record("screenCaptured", "Worker frame", snapshot_file_name=f_name)
                if uia:
                    a_name = self.trace_recorder.save_uia_snapshot(uia)
                    self.trace_recorder.record(
                        "axCaptured", f"UIA: {uia.app_name} ({uia.total_node_count} nodes)", snapshot_file_name=a_name
                    )
            return WorkerSnapshotBundle(
                frame.jpeg_bytes,
                uia,
                self._latest_geometry,
                desktop_context=desktop_digest,
            )

        async def _safety_ctx(target_node, intent):  # type: ignore[no-untyped-def]
            _, proc_name = get_foreground_process_info()
            focused = await asyncio.to_thread(self.uia_inspector.focused_element, self._latest_geometry)
            return SafetyEvaluationContext(
                mode=self.config.operating_mode,
                dry_run=self.config.dry_run,
                emergency_stopped=self.emergency_stopped,
                human_takeover_active=self.human_takeover_active,
                target_element=target_node,
                focused_element=focused,
                active_process_name=proc_name,
                spoken_intent=intent,
            )

        async def _exec(action, geom, uia):  # type: ignore[no-untyped-def]
            await self.interrupt_coordinator.set_agent_executing(True)
            try:
                vdesk = self.capture_service.virtual_desktop_bounds()
                await self.input_executor.execute(action, geom, vdesk, uia)
            finally:
                await self.interrupt_coordinator.set_agent_executing(False)

        env = WorkerEnvironment(
            observe=_observe,
            safety_context=_safety_ctx,
            request_confirmation=lambda act, rsn, cat: self.request_user_confirmation(
                act.target_hint or act.kind, rsn, cat, act.target_point
            ),
            show_annotation=lambda item: self._async_show_annotation(item),
            execute_action=_exec,
            on_progress=lambda u: self._async_progress(u.step_index, u.message),
            trace_recorder=self.trace_recorder,
        )

        async def _run() -> None:
            try:
                outcome = await self.worker_runner.run_task(goal, provider, env, max_steps=10)
            except asyncio.CancelledError:
                return
            self.is_worker_running = False
            self._mark_voice_activity()
            msg = f"Worker {outcome.kind} ({outcome.steps_executed} steps): {outcome.summary or outcome.reason or ''}"
            self.callbacks.on_log(msg)
            if outcome.kind == "failed" and self.callbacks.on_error_banner:
                self.callbacks.on_error_banner(outcome.reason or msg)
            self._update_hud(
                LiveSessionState.LISTENING if self.is_live_active else LiveSessionState.IDLE,
                (outcome.summary or "").strip() or msg,
            )
            spoken_text = self._format_worker_spoken_outcome(
                outcome.kind,
                outcome.steps_executed,
                outcome.summary,
                outcome.reason,
            )
            self.audio.flush_playback()
            self._pending_ai_transcript = ""
            self._suppress_live_output = False
            if spoken_text and notify_client and self.is_live_active:
                try:
                    await notify_client.speak_assistant_text(spoken_text)
                except Exception as exc:
                    self.callbacks.on_log(f"Failed to broadcast worker result: {exc}")
            self.callbacks.on_traces_changed()

        self._worker_task = asyncio.create_task(_run())

    async def cancel_worker_task(self) -> None:
        self._suppress_live_output = False
        self._pending_ai_transcript = ""
        await self.worker_runner.cancel()
        if self._worker_task:
            self._worker_task.cancel()
            self._worker_task = None
        self.is_worker_running = False
        self.resolve_confirmation(False)

    # MARK: - Confirmation, Emergency Stop & Diagnostics

    async def request_user_confirmation(
        self,
        summary: str,
        reason: str,
        category: HighRiskCategory,
        highlight_point: NormalizedPoint | None,
    ) -> bool:
        if highlight_point is not None:
            self.callbacks.on_show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(max(0.0, highlight_point.x - 32.0), max(0.0, highlight_point.y - 22.0), 64.0, 44.0),
                    style=AnnotationStyle.HIGHLIGHT,
                    label=f"Confirm: {summary}",
                    color_hex="#F59E0B",
                    ttl_seconds=20.0,
                )
            )
        self._update_hud(LiveSessionState.AWAITING_CONFIRMATION, f"Confirm: {summary}?", awaiting_confirmation=True)
        self.callbacks.on_log(f"Confirmation required ({category.value}): {reason}")
        fut: asyncio.Future[bool] = self.loop.create_future()
        if self._pending_confirm_future and not self._pending_confirm_future.done():
            self._pending_confirm_future.set_result(False)
        self._pending_confirm_future = fut
        return await fut

    def resolve_confirmation(self, approved: bool) -> None:
        self.callbacks.on_clear_annotations()
        if self._pending_confirm_future and not self._pending_confirm_future.done():
            self._pending_confirm_future.set_result(approved)
        self._pending_confirm_future = None
        self._update_hud(
            LiveSessionState.LISTENING if self.is_live_active else LiveSessionState.IDLE,
            "Confirmed" if approved else "Cancelled",
        )

    async def trigger_emergency_stop(self, source: str) -> None:
        self.emergency_stopped = True
        self.audio.flush_playback()
        await self.cancel_worker_task()
        self.callbacks.on_clear_annotations()
        self._update_hud(LiveSessionState.EMERGENCY_STOPPED, f"{self.t('hud_stopped')} ({source})")
        self.callbacks.on_log(f"EMERGENCY STOP triggered by {source}")
        if self.trace_recorder:
            self.trace_recorder.record("emergencyStop", f"Triggered by {source}")

    async def trigger_human_takeover(self) -> None:
        self.human_takeover_active = True
        await self.cancel_worker_task()
        self._update_hud(LiveSessionState.PAUSED_BY_TAKEOVER, self.t("hud_paused_takeover"))
        self.callbacks.on_log("Human mouse takeover detected; yielded control.")
        if self.trace_recorder:
            self.trace_recorder.record("humanTakeover", "Mouse moved by user during execution")

    def toggle_mode(self) -> None:
        self.config.operating_mode = (
            OperatingMode.ACT if self.config.operating_mode == OperatingMode.GUIDE else OperatingMode.GUIDE
        )
        self.save_config()
        self._update_hud(self._state, f"Mode -> {self.config.operating_mode.value}")

    async def run_screen_capture_demo(self) -> None:
        started = time.perf_counter()
        frame = await self.capture_service.capture_frame(self.config.privacy)
        latency = int((time.perf_counter() - started) * 1000)
        g = frame.metadata.display_geometry
        summary = f"{g.pixel_width}x{g.pixel_height} • {frame.metadata.byte_count // 1024} KB • {latency}ms • masked {frame.metadata.masked_window_count} private windows"
        self.callbacks.on_capture_summary(summary)
        self.callbacks.on_log(f"Screen captured: {summary}")
        if self.trace_recorder:
            snap = self.trace_recorder.save_frame_snapshot(frame.jpeg_bytes)
            self.trace_recorder.record("screenCaptured", summary, latency_ms=latency, snapshot_file_name=snap)
            self.callbacks.on_traces_changed()

    async def run_uia_demo(self) -> None:
        started = time.perf_counter()
        snap = await asyncio.to_thread(self.uia_inspector.capture_frontmost_window, self._latest_geometry)
        latency = int((time.perf_counter() - started) * 1000)
        if snap is None:
            msg = "UIA snapshot unavailable (run on Windows with uiautomation installed)."
            self.callbacks.on_uia_summary(msg)
            self.callbacks.on_log(msg)
            return
        summary = f'{snap.app_name} — "{snap.window_title or "Untitled"}" • {snap.total_node_count} UIA nodes • {latency}ms'
        self.callbacks.on_uia_summary(summary)
        self.callbacks.on_log(f"UIA captured: {summary}")
        if self.trace_recorder:
            file_name = self.trace_recorder.save_uia_snapshot(snap)
            self.trace_recorder.record("axCaptured", summary, latency_ms=latency, snapshot_file_name=file_name)
            self.callbacks.on_traces_changed()

    def apply_doubao_full_stack_preset(self) -> None:
        self.config.live_provider = ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model=DoubaoBinaryProtocol.DEFAULT_RESOURCE_ID,
            base_url=DEFAULT_DOUBAO_REALTIME_URL,
            app_id=self.config.live_provider.app_id,
            speaker=self.config.live_provider.speaker or DEFAULT_DOUBAO_SPEAKER,
        )
        self.config.worker_provider = ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model=DEFAULT_DOUBAO_ARK_MODEL,
            base_url=DEFAULT_DOUBAO_ARK_BASE_URL,
        )
        self.save_config()
        self.callbacks.on_log("Applied Doubao Full Stack (CN Direct) preset.")

    def apply_gemini_full_stack_preset(self) -> None:
        self.config.live_provider = ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-4-live",
            base_url=None,
        )
        self.config.worker_provider = ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-3.5-flash-lite",
            base_url=None,
        )
        self.save_config()
        self.callbacks.on_log("Applied Gemini Full Stack (Fast) preset.")

    def apply_hybrid_preset(self) -> None:
        self.config.live_provider = ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-4-live",
            base_url=None,
        )
        self.config.worker_provider = ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model=DEFAULT_DOUBAO_ARK_MODEL,
            base_url=DEFAULT_DOUBAO_ARK_BASE_URL,
        )
        self.save_config()
        self.callbacks.on_log("Applied Gemini Live + Doubao Vision preset.")

    def save_api_key(self, provider: ProviderKind, key: str) -> None:
        if key.strip():
            self.credentials.save_api_key(key.strip(), provider)
            self.callbacks.on_log(f"Saved {provider.display_name} key to Credential Manager.")
        else:
            self.credentials.delete_api_key(provider)
            self.callbacks.on_log(f"Removed {provider.display_name} key.")

    def has_doubao_speech_token(self) -> bool:
        return self.credentials.secret(DOUBAO_SPEECH_ACCOUNT, DOUBAO_SPEECH_ENV_VAR) is not None

    def save_doubao_speech_token(self, token: str) -> None:
        if token.strip():
            self.credentials.save_secret(token.strip(), DOUBAO_SPEECH_ACCOUNT)
            self.callbacks.on_log("Saved Doubao Speech Access Token to Credential Manager.")
        else:
            self.credentials.delete_secret(DOUBAO_SPEECH_ACCOUNT)
            self.callbacks.on_log("Removed Doubao Speech Access Token.")

    async def _async_show_annotation(self, item: AnnotationItem) -> None:
        self.callbacks.on_show_annotation(item)

    async def _async_progress(self, step: int, message: str) -> None:
        self._update_hud(LiveSessionState.RUNNING_WORKER_TASK, f"Worker [{step}]: {message}")
        self.callbacks.on_log(f"Worker [{step}]: {message}")

    def _update_hud(
        self,
        state: LiveSessionState,
        subtitle: str,
        awaiting_confirmation: bool = False,
    ) -> None:
        self._state = state
        self.callbacks.on_hud_update(
            state,
            self.config.operating_mode,
            self.config.dry_run,
            subtitle,
            awaiting_confirmation,
        )
