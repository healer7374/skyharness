from __future__ import annotations

import asyncio
import base64
import json
import uuid
from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Any

import websockets

from ..core.config import CredentialStore, KeyringCredentialStore, ProviderEndpointConfig, ProviderKind
from ..core.i18n import L10n, ResolvedLanguage, VoiceLanguagePreference
from ..core.models import (
    OperatingMode,
    RealtimeSessionEvent,
    RealtimeToolCall,
    RealtimeToolResponse,
)


@dataclass(frozen=True)
class ReconnectBackoffPolicy:
    """Exponential backoff policy matching macOS `SkyLive.ReconnectBackoffPolicy` 1:1."""

    max_attempts: int = 5
    base_delay_seconds: float = 1.0
    max_delay_seconds: float = 16.0

    def delay_for_attempt(self, attempt: int) -> float | None:
        if attempt < 1 or attempt > self.max_attempts:
            return None
        return min(self.base_delay_seconds * (2.0 ** (attempt - 1)), self.max_delay_seconds)

    @staticmethod
    def is_non_retryable_error(message: str) -> bool:
        lower = message.lower()
        markers = (
            "401", "403", "unauthorized", "forbidden",
            "api_key_invalid", "invalid api key", "permission_denied",
        )
        return any(m in lower for m in markers)


class GeminiLiveClient:
    """Async Gemini Live Bidi WebSocket client with `sessionResumption` handles, `goAway`
    graceful reconnect, and exponential backoff matching macOS `SkyLive.GeminiLiveClient`."""

    supports_native_vision: bool = True

    def __init__(
        self,
        endpoint: ProviderEndpointConfig | None = None,
        credential_store: CredentialStore | None = None,
        backoff_policy: ReconnectBackoffPolicy | None = None,
    ) -> None:
        self.endpoint = endpoint or ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-4-live",
            base_url=None,
        )
        self._creds = credential_store or KeyringCredentialStore()
        self._backoff = backoff_policy or ReconnectBackoffPolicy()
        self._ws: Any = None
        self._queue: asyncio.Queue[RealtimeSessionEvent | None] = asyncio.Queue()
        self._recv_task: asyncio.Task[None] | None = None
        self._system_instruction: str = ""
        self._api_key: str = ""
        self._resumption_handle: str | None = None
        self._user_disconnected: bool = False
        self._reconnect_attempt: int = 0
        self._setup_complete: bool = False

    async def connect(self, system_instruction: str) -> None:
        api_key = self._creds.api_key(ProviderKind.GEMINI)
        if not api_key:
            raise RuntimeError("Missing GEMINI_API_KEY. Configure it in Settings or environment.")

        self._system_instruction = system_instruction
        self._api_key = api_key
        self._user_disconnected = False
        self._reconnect_attempt = 0
        await self._open_socket_and_setup()

    async def disconnect(self) -> None:
        self._user_disconnected = True
        self._setup_complete = False
        if self._recv_task is not None:
            self._recv_task.cancel()
            self._recv_task = None
        if self._ws is not None:
            try:
                await self._ws.close()
            except Exception:
                pass
            self._ws = None
        self._resumption_handle = None
        await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason="Client disconnected"))
        await self._queue.put(None)

    async def events(self) -> AsyncIterator[RealtimeSessionEvent]:
        while True:
            item = await self._queue.get()
            if item is None:
                break
            yield item

    @staticmethod
    def build_audio_input_payload(pcm16_data: bytes) -> dict[str, Any]:
        return {
            "realtimeInput": {
                "audio": {
                    "mimeType": "audio/pcm;rate=16000",
                    "data": base64.b64encode(pcm16_data).decode("ascii"),
                }
            }
        }

    @staticmethod
    def build_video_input_payload(jpeg_data: bytes) -> dict[str, Any]:
        return {
            "realtimeInput": {
                "video": {
                    "mimeType": "image/jpeg",
                    "data": base64.b64encode(jpeg_data).decode("ascii"),
                }
            }
        }

    async def send_audio_pcm(self, pcm16_data: bytes) -> None:
        if self._ws is None or not self._setup_complete:
            return
        await self._send_json(self.build_audio_input_payload(pcm16_data))

    async def send_video_frame_jpeg(self, jpeg_data: bytes) -> None:
        if self._ws is None or not self._setup_complete:
            return
        await self._send_json(self.build_video_input_payload(jpeg_data))

    async def send_activity_signal(self, active: bool) -> None:
        key = "activityStart" if active else "activityEnd"
        await self._send_json({"realtimeInput": {key: {}}})

    async def send_text_turn(self, text: str) -> None:
        await self._send_json(
            {
                "clientContent": {
                    "turns": [{"role": "user", "parts": [{"text": text}]}],
                    "turnComplete": True,
                }
            }
        )

    async def speak_assistant_text(self, text: str) -> None:
        await self.send_text_turn(f"[Background Worker Update] {text}")

    async def update_system_context(self, instruction: str) -> None:
        self._system_instruction = instruction

    async def send_tool_response(self, response: RealtimeToolResponse) -> None:
        await self._send_json(
            {
                "toolResponse": {
                    "functionResponses": [
                        {
                            "id": response.call_id,
                            "name": response.name,
                            "response": {
                                "result": response.output_json,
                                "isError": response.is_error,
                            },
                        }
                    ]
                }
            }
        )

    def build_websocket_url(self, api_key: str) -> str:
        base = (self.endpoint.base_url or "").strip()
        if base:
            ws_base = base.replace("https://", "wss://").replace("http://", "ws://").rstrip("/")
        else:
            ws_base = "wss://generativelanguage.googleapis.com"
        return f"{ws_base}/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key={api_key}"

    def build_setup_payload(self, system_instruction: str, resumption_handle: str | None = None) -> dict[str, Any]:
        model = self.endpoint.model
        model_path = model if model.startswith("models/") else f"models/{model}"
        resumption: dict[str, Any] = {}
        if resumption_handle:
            resumption["handle"] = resumption_handle
        return {
            "setup": {
                "model": model_path,
                "generationConfig": {"responseModalities": ["AUDIO"]},
                "sessionResumption": resumption,
                "inputAudioTranscription": {},
                "outputAudioTranscription": {},
                "systemInstruction": {"parts": [{"text": system_instruction}]},
                "tools": [{"functionDeclarations": self.tool_declarations()}],
            }
        }

    async def _open_socket_and_setup(self) -> None:
        self._setup_complete = False
        if self._ws is not None:
            try:
                await self._ws.close()
            except Exception:
                pass
        url = self.build_websocket_url(self._api_key)
        self._ws = await websockets.connect(url, max_size=16 * 1024 * 1024)
        await self._send_json(self.build_setup_payload(self._system_instruction, self._resumption_handle))
        # Wait for setupComplete handshake before allowing audio/video frames.
        await self._ws.recv()
        self._setup_complete = True
        self._reconnect_attempt = 0
        await self._queue.put(RealtimeSessionEvent(kind="connected"))
        self._recv_task = asyncio.create_task(self._receive_loop(self._ws))

    async def _send_json(self, obj: dict[str, Any]) -> None:
        if self._ws is None:
            raise RuntimeError("GeminiLiveClient is not connected.")
        await self._ws.send(json.dumps(obj))

    async def _receive_loop(self, ws: Any) -> None:
        try:
            async for raw in ws:
                payload = raw.encode("utf-8") if isinstance(raw, str) else raw
                for event in self.parse_server_message(payload):
                    if event.kind == "sessionResumptionHandleUpdated" and event.text:
                        self._resumption_handle = event.text
                    await self._queue.put(event)
                    if event.kind == "serverGoAway":
                        await self._attempt_reconnect("Server requested graceful reconnect (goAway)")
                        return
            if not self._user_disconnected:
                await self._attempt_reconnect("WebSocket closed by server")
        except asyncio.CancelledError:
            return
        except Exception as exc:
            if self._user_disconnected:
                return
            msg = str(exc)
            if ReconnectBackoffPolicy.is_non_retryable_error(msg):
                await self._queue.put(RealtimeSessionEvent(kind="error", text=f"Authentication failed: {msg}"))
                await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=msg))
                await self._queue.put(None)
                return
            await self._attempt_reconnect(msg)

    async def _attempt_reconnect(self, reason: str) -> None:
        self._ws = None
        while not self._user_disconnected:
            self._reconnect_attempt += 1
            delay = self._backoff.delay_for_attempt(self._reconnect_attempt)
            if delay is None:
                await self._queue.put(
                    RealtimeSessionEvent(
                        kind="error",
                        text=f"Reconnect exhausted after {self._backoff.max_attempts} attempts: {reason}",
                    )
                )
                await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=reason))
                await self._queue.put(None)
                return
            await self._queue.put(
                RealtimeSessionEvent(
                    kind="reconnecting",
                    attempt=self._reconnect_attempt,
                    delay_seconds=delay,
                    reason=reason,
                )
            )
            await asyncio.sleep(delay)
            if self._user_disconnected:
                return
            try:
                await self._open_socket_and_setup()
                return
            except Exception as exc:
                msg = str(exc)
                if ReconnectBackoffPolicy.is_non_retryable_error(msg):
                    await self._queue.put(RealtimeSessionEvent(kind="error", text=f"Authentication failed: {msg}"))
                    await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=msg))
                    await self._queue.put(None)
                    return

    @staticmethod
    def parse_server_message(raw_data: bytes) -> list[RealtimeSessionEvent]:
        try:
            root = json.loads(raw_data.decode("utf-8"))
        except Exception:
            return []
        if not isinstance(root, dict):
            return []

        events: list[RealtimeSessionEvent] = []

        resumption = root.get("sessionResumptionUpdate")
        if isinstance(resumption, dict) and resumption.get("newHandle"):
            events.append(
                RealtimeSessionEvent(
                    kind="sessionResumptionHandleUpdated",
                    text=str(resumption["newHandle"]),
                )
            )

        go_away = root.get("goAway")
        if isinstance(go_away, dict):
            raw_tl = str(go_away.get("timeLeft") or "").strip().rstrip("s")
            try:
                sec = float(raw_tl) if raw_tl else None
            except ValueError:
                sec = None
            events.append(RealtimeSessionEvent(kind="serverGoAway", delay_seconds=sec))

        sc = root.get("serverContent")
        if isinstance(sc, dict):
            if sc.get("interrupted") is True:
                events.append(RealtimeSessionEvent(kind="interrupted"))
            in_t = sc.get("inputTranscription")
            if isinstance(in_t, dict) and in_t.get("text"):
                events.append(
                    RealtimeSessionEvent(
                        kind="inputTranscript",
                        text=str(in_t["text"]),
                        is_final=bool(in_t.get("finished", False)),
                    )
                )
            out_t = sc.get("outputTranscription")
            if isinstance(out_t, dict) and out_t.get("text"):
                events.append(
                    RealtimeSessionEvent(
                        kind="outputTranscript",
                        text=str(out_t["text"]),
                        is_final=bool(out_t.get("finished", False)),
                    )
                )
            model_turn = sc.get("modelTurn")
            if isinstance(model_turn, dict):
                turn_complete = bool(sc.get("turnComplete", False))
                for part in model_turn.get("parts") or []:
                    if not isinstance(part, dict):
                        continue
                    if part.get("text"):
                        events.append(
                            RealtimeSessionEvent(
                                kind="outputTranscript",
                                text=str(part["text"]),
                                is_final=turn_complete,
                            )
                        )
                    inline = part.get("inlineData")
                    if isinstance(inline, dict) and inline.get("data"):
                        try:
                            pcm = base64.b64decode(inline["data"])
                            events.append(RealtimeSessionEvent(kind="audioOutputPCM", audio_pcm=pcm))
                        except Exception:
                            pass

        cancel = root.get("toolCallCancellation")
        if isinstance(cancel, dict) and cancel.get("ids"):
            events.append(RealtimeSessionEvent(kind="interrupted"))

        tc = root.get("toolCall")
        if isinstance(tc, dict):
            for call in tc.get("functionCalls") or []:
                if not isinstance(call, dict):
                    continue
                call_id = str(call.get("id") or uuid.uuid4())
                name = str(call.get("name") or "")
                args_json = json.dumps(call.get("args") or {})
                events.append(
                    RealtimeSessionEvent(
                        kind="toolCallRequested",
                        tool_call=RealtimeToolCall(id=call_id, name=name, arguments_json=args_json),
                    )
                )

        return events

    @staticmethod
    def default_system_instruction(
        mode: OperatingMode,
        ui_language: ResolvedLanguage = ResolvedLanguage.EN,
        voice_preference: VoiceLanguagePreference = VoiceLanguagePreference.FOLLOW_UI,
    ) -> str:
        mode_note = (
            "Current mode is GUIDE: NEVER click or type; use highlight_region and draw_arrow to guide the user visually."
            if mode == OperatingMode.GUIDE
            else "Current mode is ACT: use Fast Path tools for instant single actions and dispatch_task for complex multi-step workflows."
        )
        lang_note = L10n.language_instruction(ui_language, voice_preference)
        return (
            "You are SkyHarness for Windows, a concise real-time desktop voice assistant seeing the user's live screen.\n"
            "All coordinates use normalized [0, 1000] where (0,0) is top-left and (1000,1000) is bottom-right.\n"
            f"{mode_note}\n"
            f"{lang_note}\n"
            "When a high-risk action awaits confirmation and the user confirms or cancels verbally, call confirm_pending_action.\n"
            "If the user redirects a running background task, call steer_task. Keep spoken responses brief and natural."
        )

    @staticmethod
    def tool_declarations() -> list[dict[str, Any]]:
        return [
            {
                "name": "highlight_region",
                "description": "Draw a visual highlight box with optional label in [0, 1000] coordinates.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "x": {"type": "NUMBER"},
                        "y": {"type": "NUMBER"},
                        "width": {"type": "NUMBER"},
                        "height": {"type": "NUMBER"},
                        "label": {"type": "STRING"},
                    },
                    "required": ["x", "y", "width", "height"],
                },
            },
            {
                "name": "draw_arrow",
                "description": "Draw a visual pointer arrow from (from_x, from_y) to (to_x, to_y).",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "from_x": {"type": "NUMBER"},
                        "from_y": {"type": "NUMBER"},
                        "to_x": {"type": "NUMBER"},
                        "to_y": {"type": "NUMBER"},
                        "label": {"type": "STRING"},
                    },
                    "required": ["from_x", "from_y", "to_x", "to_y"],
                },
            },
            {
                "name": "clear_annotations",
                "description": "Clear all on-screen visual highlights and arrows.",
                "parameters": {"type": "OBJECT", "properties": {}},
            },
            {
                "name": "click_point",
                "description": "Fast Path: click a visible element at [0, 1000] coordinates.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "x": {"type": "NUMBER"},
                        "y": {"type": "NUMBER"},
                        "button": {"type": "STRING"},
                        "click_count": {"type": "INTEGER"},
                        "target_hint": {"type": "STRING"},
                    },
                    "required": ["x", "y"],
                },
            },
            {
                "name": "type_text",
                "description": "Fast Path: type or paste text into the currently focused field.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "text": {"type": "STRING"},
                        "target_hint": {"type": "STRING"},
                    },
                    "required": ["text"],
                },
            },
            {
                "name": "key_combo",
                "description": "Fast Path: press a Windows keyboard shortcut (e.g. control+c, enter).",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "key": {"type": "STRING"},
                        "modifiers": {"type": "ARRAY", "items": {"type": "STRING"}},
                        "target_hint": {"type": "STRING"},
                    },
                    "required": ["key"],
                },
            },
            {
                "name": "scroll",
                "description": "Fast Path: scroll vertically/horizontally.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {
                        "x": {"type": "NUMBER"},
                        "y": {"type": "NUMBER"},
                        "delta_x": {"type": "INTEGER"},
                        "delta_y": {"type": "INTEGER"},
                    },
                    "required": ["delta_y"],
                },
            },
            {
                "name": "open_app",
                "description": "Fast Path: launch or switch to a Windows app.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {"name": {"type": "STRING"}},
                    "required": ["name"],
                },
            },
            {
                "name": "dispatch_task",
                "description": "Slow Path: delegate a multi-step workflow to the async background Worker.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {"goal": {"type": "STRING"}},
                    "required": ["goal"],
                },
            },
            {
                "name": "steer_task",
                "description": "Send mid-task instructions to the running Worker.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {"instruction": {"type": "STRING"}},
                    "required": ["instruction"],
                },
            },
            {
                "name": "cancel_task",
                "description": "Cancel the running Worker task.",
                "parameters": {"type": "OBJECT", "properties": {}},
            },
            {
                "name": "confirm_pending_action",
                "description": "Approve or deny a pending high-risk confirmation prompt by voice.",
                "parameters": {
                    "type": "OBJECT",
                    "properties": {"approved": {"type": "BOOLEAN"}},
                    "required": ["approved"],
                },
            },
        ]
