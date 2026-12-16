from __future__ import annotations

import asyncio
import base64
import json
import uuid
from collections.abc import AsyncIterator
from typing import Any

import websockets

from ..core.config import CredentialStore, KeyringCredentialStore, ProviderEndpointConfig, ProviderKind
from ..core.models import (
    OperatingMode,
    RealtimeSessionEvent,
    RealtimeToolCall,
    RealtimeToolResponse,
)


class GeminiLiveClient:
    """Async Gemini Live Bidi WebSocket client matching macOS `SkyLive.GeminiLiveClient` 1:1."""

    def __init__(
        self,
        endpoint: ProviderEndpointConfig | None = None,
        credential_store: CredentialStore | None = None,
    ) -> None:
        self.endpoint = endpoint or ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-2.5-flash-native-audio-preview",
            base_url=None,
        )
        self._creds = credential_store or KeyringCredentialStore()
        self._ws: Any = None
        self._queue: asyncio.Queue[RealtimeSessionEvent | None] = asyncio.Queue()
        self._recv_task: asyncio.Task[None] | None = None

    async def connect(self, system_instruction: str) -> None:
        api_key = self._creds.api_key(ProviderKind.GEMINI)
        if not api_key:
            raise RuntimeError("Missing GEMINI_API_KEY. Configure it in Settings or environment.")

        url = self.build_websocket_url(api_key)
        self._ws = await websockets.connect(url, max_size=16 * 1024 * 1024)
        await self._send_json(self.build_setup_payload(system_instruction))
        await self._queue.put(RealtimeSessionEvent(kind="connected"))
        self._recv_task = asyncio.create_task(self._receive_loop())

    async def disconnect(self) -> None:
        if self._recv_task is not None:
            self._recv_task.cancel()
            self._recv_task = None
        if self._ws is not None:
            try:
                await self._ws.close()
            except Exception:
                pass
            self._ws = None
        await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason="Client disconnected"))
        await self._queue.put(None)

    async def events(self) -> AsyncIterator[RealtimeSessionEvent]:
        while True:
            item = await self._queue.get()
            if item is None:
                break
            yield item

    async def send_audio_pcm(self, pcm16_data: bytes) -> None:
        await self._send_json(
            {
                "realtimeInput": {
                    "mediaChunks": [
                        {
                            "mimeType": "audio/pcm;rate=16000",
                            "data": base64.b64encode(pcm16_data).decode("ascii"),
                        }
                    ]
                }
            }
        )

    async def send_video_frame_jpeg(self, jpeg_data: bytes) -> None:
        await self._send_json(
            {
                "realtimeInput": {
                    "mediaChunks": [
                        {
                            "mimeType": "image/jpeg",
                            "data": base64.b64encode(jpeg_data).decode("ascii"),
                        }
                    ]
                }
            }
        )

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

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        model = self.endpoint.model
        model_path = model if model.startswith("models/") else f"models/{model}"
        return {
            "setup": {
                "model": model_path,
                "generationConfig": {"responseModalities": ["AUDIO"]},
                "inputAudioTranscription": {},
                "outputAudioTranscription": {},
                "systemInstruction": {"parts": [{"text": system_instruction}]},
                "tools": [{"functionDeclarations": self.tool_declarations()}],
            }
        }

    async def _send_json(self, obj: dict[str, Any]) -> None:
        if self._ws is None:
            raise RuntimeError("GeminiLiveClient is not connected.")
        await self._ws.send(json.dumps(obj))

    async def _receive_loop(self) -> None:
        try:
            async for raw in self._ws:
                payload = raw.encode("utf-8") if isinstance(raw, str) else raw
                for event in self.parse_server_message(payload):
                    await self._queue.put(event)
        except asyncio.CancelledError:
            return
        except Exception as exc:
            await self._queue.put(RealtimeSessionEvent(kind="error", text=str(exc)))
            await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=str(exc)))
            await self._queue.put(None)

    @staticmethod
    def parse_server_message(raw_data: bytes) -> list[RealtimeSessionEvent]:
        try:
            root = json.loads(raw_data.decode("utf-8"))
        except Exception:
            return []
        if not isinstance(root, dict):
            return []

        events: list[RealtimeSessionEvent] = []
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
    def default_system_instruction(mode: OperatingMode) -> str:
        mode_note = (
            "Current mode is GUIDE: NEVER click or type; use highlight_region and draw_arrow to guide the user visually."
            if mode == OperatingMode.GUIDE
            else "Current mode is ACT: use Fast Path tools for instant single actions and dispatch_task for complex multi-step workflows."
        )
        return (
            "You are SkyHarness for Windows, a concise real-time desktop voice assistant seeing the user's live screen.\n"
            "All coordinates use normalized [0, 1000] where (0,0) is top-left and (1000,1000) is bottom-right.\n"
            f"{mode_note}\n"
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
