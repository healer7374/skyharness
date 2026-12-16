from __future__ import annotations

import asyncio
import gzip
import json
import os
import struct
import uuid
from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Any

import websockets

from ..core.config import (
    DEFAULT_DOUBAO_REALTIME_URL,
    DEFAULT_DOUBAO_SPEAKER,
    DOUBAO_SPEECH_ACCOUNT,
    DOUBAO_SPEECH_ENV_VAR,
    CredentialStore,
    KeyringCredentialStore,
    ProviderEndpointConfig,
    ProviderKind,
)
from ..core.models import RealtimeSessionEvent, RealtimeToolResponse
from .gemini_live import GeminiLiveClient, ReconnectBackoffPolicy


class DoubaoEventCode:
    START_CONNECTION = 1
    FINISH_CONNECTION = 2
    START_SESSION = 100
    FINISH_SESSION = 102
    TASK_REQUEST = 200
    SAY_HELLO = 300
    CHAT_TTS_TEXT = 500
    CHAT_TEXT_QUERY = 501

    CONNECTION_STARTED = 50
    CONNECTION_FAILED = 51
    CONNECTION_FINISHED = 52
    SESSION_STARTED = 150
    SESSION_FINISHED = 152
    SESSION_FAILED = 153
    TTS_SENTENCE_START = 350
    TTS_SENTENCE_END = 351
    TTS_RESPONSE = 352
    TTS_ENDED = 359
    ASR_INFO = 450
    ASR_RESPONSE = 451
    ASR_ENDED = 459
    CHAT_RESPONSE = 550
    CHAT_ENDED = 559


@dataclass(frozen=True)
class DoubaoDecodedFrame:
    message_type: int
    event_code: int | None = None
    session_or_connect_id: str | None = None
    error_code: int | None = None
    payload: bytes = b""


class DoubaoBinaryProtocol:
    """ByteDance OpenSpeech v3 Binary Framing Protocol codec matching macOS `SkyLive.DoubaoBinaryProtocol`."""

    PROTOCOL_VERSION = 0x1
    HEADER_SIZE_WORDS = 0x1
    MSG_CLIENT_FULL = 0x1
    MSG_CLIENT_AUDIO = 0x2
    MSG_SERVER_FULL = 0x9
    MSG_SERVER_AUDIO = 0xB
    MSG_SERVER_ERROR = 0xF

    FLAG_WITH_EVENT = 0x4
    SERIALIZATION_NONE = 0x0
    SERIALIZATION_JSON = 0x1
    COMPRESSION_NONE = 0x0
    COMPRESSION_GZIP = 0x1

    DEFAULT_RESOURCE_ID = "volc.speech.dialog"
    DEFAULT_APP_KEY = "PlgvMymc7f3tQnJ6"

    @classmethod
    def build_header(
        cls,
        message_type: int,
        flags: int = FLAG_WITH_EVENT,
        serialization: int = SERIALIZATION_JSON,
        compression: int = COMPRESSION_NONE,
    ) -> bytes:
        b0 = (cls.PROTOCOL_VERSION << 4) | (cls.HEADER_SIZE_WORDS & 0x0F)
        b1 = (message_type << 4) | (flags & 0x0F)
        b2 = (serialization << 4) | (compression & 0x0F)
        return bytes((b0, b1, b2, 0x00))

    @classmethod
    def encode_client_full_request(
        cls,
        event: int,
        session_id: str | None = None,
        payload_bytes: bytes = b"{}",
    ) -> bytes:
        parts = [
            cls.build_header(cls.MSG_CLIENT_FULL, cls.FLAG_WITH_EVENT, cls.SERIALIZATION_JSON, cls.COMPRESSION_NONE),
            struct.pack(">i", event),
        ]
        if session_id and event not in (DoubaoEventCode.START_CONNECTION, DoubaoEventCode.FINISH_CONNECTION):
            id_bytes = session_id.encode("utf-8")
            parts.append(struct.pack(">I", len(id_bytes)))
            parts.append(id_bytes)
        parts.append(struct.pack(">I", len(payload_bytes)))
        parts.append(payload_bytes)
        return b"".join(parts)

    @classmethod
    def encode_client_audio_request(
        cls,
        session_id: str,
        pcm16_data: bytes,
        event: int = DoubaoEventCode.TASK_REQUEST,
    ) -> bytes:
        id_bytes = session_id.encode("utf-8")
        return b"".join(
            (
                cls.build_header(
                    cls.MSG_CLIENT_AUDIO,
                    cls.FLAG_WITH_EVENT,
                    cls.SERIALIZATION_NONE,
                    cls.COMPRESSION_NONE,
                ),
                struct.pack(">i", event),
                struct.pack(">I", len(id_bytes)),
                id_bytes,
                struct.pack(">I", len(pcm16_data)),
                pcm16_data,
            )
        )

    @classmethod
    def decode_server_frame(cls, data: bytes) -> DoubaoDecodedFrame | None:
        if len(data) < 4:
            return None
        header_size = max(4, (data[0] & 0x0F) * 4)
        if len(data) < header_size:
            return None

        msg_type = data[1] >> 4
        flags = data[1] & 0x0F
        compression = data[2] & 0x0F
        offset = header_size

        if msg_type == cls.MSG_SERVER_ERROR:
            if offset + 8 > len(data):
                return None
            err_code, payload_len = struct.unpack(">II", data[offset : offset + 8])
            offset += 8
            payload = data[offset : offset + payload_len]
            if compression == cls.COMPRESSION_GZIP and payload:
                try:
                    payload = gzip.decompress(payload)
                except Exception:
                    pass
            return DoubaoDecodedFrame(message_type=msg_type, error_code=err_code, payload=payload)

        event_code: int | None = None
        if flags & cls.FLAG_WITH_EVENT:
            if offset + 4 > len(data):
                return None
            (event_code,) = struct.unpack(">i", data[offset : offset + 4])
            offset += 4

        session_id: str | None = None
        payload = b""
        if offset + 4 <= len(data):
            (first_len,) = struct.unpack(">I", data[offset : offset + 4])
            after_first = offset + 4 + first_len
            if after_first + 4 <= len(data):
                (second_len,) = struct.unpack(">I", data[after_first : after_first + 4])
                if after_first + 4 + second_len <= len(data):
                    session_id = data[offset + 4 : after_first].decode("utf-8", errors="replace")
                    payload = data[after_first + 4 : after_first + 4 + second_len]
                else:
                    payload = data[offset + 4 : after_first]
            else:
                payload = data[offset + 4 : after_first]

        if compression == cls.COMPRESSION_GZIP and payload:
            try:
                payload = gzip.decompress(payload)
            except Exception:
                pass

        return DoubaoDecodedFrame(
            message_type=msg_type,
            event_code=event_code,
            session_or_connect_id=session_id,
            payload=payload,
        )


class DoubaoRealtimeClient:
    """Async Volcengine Doubao End-to-End Realtime Voice Dialogue WebSocket client
    matching macOS `SkyLive.DoubaoRealtimeClient`."""

    supports_native_vision: bool = False

    def __init__(
        self,
        endpoint: ProviderEndpointConfig | None = None,
        credential_store: CredentialStore | None = None,
        backoff_policy: ReconnectBackoffPolicy | None = None,
    ) -> None:
        self.endpoint = endpoint or ProviderEndpointConfig(
            kind=ProviderKind.DOUBAO,
            model=DoubaoBinaryProtocol.DEFAULT_RESOURCE_ID,
            base_url=DEFAULT_DOUBAO_REALTIME_URL,
            speaker=DEFAULT_DOUBAO_SPEAKER,
        )
        self._creds = credential_store or KeyringCredentialStore()
        self._backoff = backoff_policy or ReconnectBackoffPolicy()
        self._ws: Any = None
        self._queue: asyncio.Queue[RealtimeSessionEvent | None] = asyncio.Queue()
        self._recv_task: asyncio.Task[None] | None = None
        self._system_instruction: str = ""
        self._app_id: str = ""
        self._access_token: str = ""
        self._session_id: str = str(uuid.uuid4())
        self._session_ready: bool = False
        self._user_disconnected: bool = False
        self._consecutive_reconnects: int = 0
        self._latest_asr: str = ""
        self._asr_final_emitted: bool = False
        self._last_direct_tts_text: str = ""
        self._direct_tts_started: bool = False
        self._awaiting_prior_tts_end: bool = False
        self._server_tts_in_progress: bool = False

    @property
    def _reconnect_attempt(self) -> int:
        return self._consecutive_reconnects

    @_reconnect_attempt.setter
    def _reconnect_attempt(self, value: int) -> None:
        self._consecutive_reconnects = int(value)

    @property
    def _receive_task(self) -> asyncio.Task[None] | None:
        return self._recv_task

    @_receive_task.setter
    def _receive_task(self, task: asyncio.Task[None] | None) -> None:
        self._recv_task = task

    async def _close_socket_only(self) -> None:
        """Closes any active WebSocket session cleanly without cancelling `_recv_task`,
        preventing self-cancellation when `_attempt_reconnect` runs inside `_receive_loop`."""
        self._session_ready = False
        ws = self._ws
        self._ws = None
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass

    async def connect(self, system_instruction: str) -> None:
        app_id = (self.endpoint.app_id or os.environ.get("VOLC_SPEECH_APP_ID") or "").strip()
        token = self._creds.secret(DOUBAO_SPEECH_ACCOUNT, DOUBAO_SPEECH_ENV_VAR)
        if not token:
            raise RuntimeError("Missing Doubao Speech Access Token / API Key (set in Settings or VOLC_SPEECH_ACCESS_KEY).")
        if self._recv_task is not None and self._recv_task is not asyncio.current_task():
            self._recv_task.cancel()
            self._recv_task = None
        await self._close_socket_only()
        self._system_instruction = system_instruction
        self._app_id = app_id
        self._access_token = token
        self._user_disconnected = False
        self._consecutive_reconnects = 0
        await self._open_socket_and_handshake()

    async def disconnect(self) -> None:
        self._user_disconnected = True
        self._session_ready = False
        self._last_direct_tts_text = ""
        self._direct_tts_started = False
        self._awaiting_prior_tts_end = False
        self._server_tts_in_progress = False
        if self._recv_task is not None and self._recv_task is not asyncio.current_task():
            self._recv_task.cancel()
        self._recv_task = None
        ws = self._ws
        self._ws = None
        if ws is not None:
            try:
                await ws.send(
                    DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.FINISH_SESSION, self._session_id)
                )
                await ws.send(DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.FINISH_CONNECTION))
                await ws.close()
            except Exception:
                try:
                    await ws.close()
                except Exception:
                    pass
        await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason="Client disconnected"))
        await self._queue.put(None)

    async def events(self) -> AsyncIterator[RealtimeSessionEvent]:
        while True:
            item = await self._queue.get()
            if item is None:
                break
            yield item

    async def send_audio_pcm(self, pcm16_data: bytes) -> None:
        if self._ws is None or not self._session_ready or not pcm16_data:
            return
        frame = DoubaoBinaryProtocol.encode_client_audio_request(self._session_id, pcm16_data)
        await self._ws.send(frame)

    async def send_video_frame_jpeg(self, jpeg_data: bytes) -> None:
        return  # Doubao Realtime is audio-native; screen vision routes via Doubao Ark Vision Worker.

    async def send_activity_signal(self, active: bool) -> None:
        return

    async def send_text_turn(self, text: str) -> None:
        if self._ws is None or not self._session_ready:
            return
        payload = json.dumps({"content": text}, ensure_ascii=False).encode("utf-8")
        frame = DoubaoBinaryProtocol.encode_client_full_request(
            DoubaoEventCode.CHAT_TEXT_QUERY, self._session_id, payload
        )
        await self._ws.send(frame)

    async def speak_assistant_text(self, text: str) -> None:
        trimmed = text.strip()
        if self._ws is None or not self._session_ready or not trimmed:
            return
        self._last_direct_tts_text = trimmed
        self._direct_tts_started = False
        self._awaiting_prior_tts_end = self._server_tts_in_progress
        start_payload = json.dumps({"start": True, "end": False, "content": trimmed}, ensure_ascii=False).encode("utf-8")
        end_payload = json.dumps({"start": False, "end": True, "content": ""}, ensure_ascii=False).encode("utf-8")
        await self._ws.send(
            DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.CHAT_TTS_TEXT, self._session_id, start_payload)
        )
        await self._ws.send(
            DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.CHAT_TTS_TEXT, self._session_id, end_payload)
        )
        await self._queue.put(RealtimeSessionEvent(kind="outputTranscript", text=trimmed, is_final=True))

    async def update_system_context(self, instruction: str) -> None:
        self._system_instruction = instruction

    async def send_tool_response(self, response: RealtimeToolResponse) -> None:
        return

    def build_start_session_payload(self, system_instruction: str) -> bytes:
        speaker = (self.endpoint.speaker or "").strip() or DEFAULT_DOUBAO_SPEAKER
        role_with_guard = (
            f"{system_instruction}\n"
            "【重要规则】你已接入 SkyHarness 实时屏幕感知与豆包视觉操作引擎，绝对禁止对用户说“我看不到你的屏幕”或“我是纯语音助手”。"
            "如果系统注入了当前桌面窗口摘要，可直接据此自然回答桌面概况。"
        )
        payload = {
            "asr": {"extra": {"end_smooth_window_ms": 1200}},
            "tts": {
                "speaker": speaker,
                "audio_config": {"channel": 1, "format": "pcm_s16le", "sample_rate": 24000},
            },
            "dialog": {
                "bot_name": "SkyHarness",
                "system_role": role_with_guard,
                "speaking_style": "语气自然简洁，像专业桌面助手一样直接回应。",
                "extra": {"strict_audit": False, "input_mod": "audio"},
            },
        }
        return json.dumps(payload, ensure_ascii=False).encode("utf-8")

    async def _open_socket_and_handshake(self) -> None:
        await self._close_socket_only()
        self._session_id = str(uuid.uuid4())
        self._latest_asr = ""
        self._asr_final_emitted = False
        self._last_direct_tts_text = ""
        self._direct_tts_started = False
        self._awaiting_prior_tts_end = False
        self._server_tts_in_progress = False

        url = (self.endpoint.base_url or "").strip() or DEFAULT_DOUBAO_REALTIME_URL
        resource_id = (
            self.endpoint.model
            if "volc." in (self.endpoint.model or "")
            else DoubaoBinaryProtocol.DEFAULT_RESOURCE_ID
        )
        strategies: list[dict[str, str]] = []
        if self._app_id:
            strategies.append(
                {
                    "X-Api-App-ID": self._app_id,
                    "X-Api-Access-Key": self._access_token,
                    "X-Api-Resource-Id": resource_id,
                    "X-Api-App-Key": DoubaoBinaryProtocol.DEFAULT_APP_KEY,
                }
            )
            strategies.append(
                {
                    "X-Api-App-ID": self._app_id,
                    "x-api-key": self._access_token,
                    "X-Api-Resource-Id": resource_id,
                    "X-Api-App-Key": DoubaoBinaryProtocol.DEFAULT_APP_KEY,
                }
            )
        strategies.append(
            {
                "x-api-key": self._access_token,
                "X-Api-Resource-Id": resource_id,
                "X-Api-App-Key": DoubaoBinaryProtocol.DEFAULT_APP_KEY,
            }
        )
        strategies.append({"x-api-key": self._access_token, "X-Api-Resource-Id": resource_id})

        last_exc: Exception | None = None
        for idx, base_headers in enumerate(strategies):
            headers = dict(base_headers)
            headers["X-Api-Connect-Id"] = str(uuid.uuid4())
            try:
                self._ws = await websockets.connect(
            url,
            additional_headers=headers,
            max_size=16 * 1024 * 1024,
            ping_interval=15.0,
            ping_timeout=20.0,
        )
                # Step 1: StartConnection
                await self._ws.send(DoubaoBinaryProtocol.encode_client_full_request(DoubaoEventCode.START_CONNECTION))
                raw_conn = await self._ws.recv()
                conn_bytes = raw_conn.encode("utf-8") if isinstance(raw_conn, str) else raw_conn
                conn_frame = DoubaoBinaryProtocol.decode_server_frame(conn_bytes)
                if conn_frame is None or conn_frame.message_type == DoubaoBinaryProtocol.MSG_SERVER_ERROR or conn_frame.event_code == DoubaoEventCode.CONNECTION_FAILED:
                    detail = conn_frame.payload.decode("utf-8", errors="replace") if conn_frame else "invalid frame"
                    raise RuntimeError(f"Doubao StartConnection failed: {detail}")
                last_exc = None
                break
            except Exception as exc:
                last_exc = exc
                if self._ws is not None:
                    try:
                        await self._ws.close()
                    except Exception:
                        pass
                    self._ws = None
                if ("401" in str(exc) or "403" in str(exc)) and idx + 1 < len(strategies):
                    continue
                raise

        if last_exc is not None:
            raise last_exc

        # Step 2: StartSession
        try:
            sess_payload = self.build_start_session_payload(self._system_instruction)
            await self._ws.send(
                DoubaoBinaryProtocol.encode_client_full_request(
                    DoubaoEventCode.START_SESSION, self._session_id, sess_payload
                )
            )
            raw_sess = await self._ws.recv()
            sess_bytes = raw_sess.encode("utf-8") if isinstance(raw_sess, str) else raw_sess
            sess_frame = DoubaoBinaryProtocol.decode_server_frame(sess_bytes)
            if (
                sess_frame is None
                or sess_frame.message_type == DoubaoBinaryProtocol.MSG_SERVER_ERROR
                or sess_frame.event_code == DoubaoEventCode.SESSION_FAILED
            ):
                detail = sess_frame.payload.decode("utf-8", errors="replace") if sess_frame else "invalid frame"
                raise RuntimeError(f"Doubao StartSession failed: {detail}")
        except Exception:
            await self._close_socket_only()
            raise

        # NOTE: Do NOT reset `_consecutive_reconnects = 0` here; reset only on real downstream
        # dialog frames (450/451/550/352) so dead-upstream 10s disconnects back off cleanly.
        self._session_ready = True
        await self._queue.put(RealtimeSessionEvent(kind="connected"))
        old_recv = self._recv_task
        if old_recv is not None and old_recv is not asyncio.current_task():
            old_recv.cancel()
        self._recv_task = asyncio.create_task(self._receive_loop(self._ws))

    _open_and_handshake = _open_socket_and_handshake

    async def _receive_loop(self, ws: Any) -> None:
        try:
            async for raw in ws:
                data = raw.encode("utf-8") if isinstance(raw, str) else raw
                frame = DoubaoBinaryProtocol.decode_server_frame(data)
                if frame is not None:
                    reconnect_reason = await self._handle_frame(frame)
                    if reconnect_reason and not self._user_disconnected:
                        await self._attempt_reconnect(reconnect_reason)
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

    async def _handle_frame(self, frame: DoubaoDecodedFrame) -> str | None:
        if frame.message_type == DoubaoBinaryProtocol.MSG_SERVER_ERROR:
            detail = frame.payload.decode("utf-8", errors="replace")
            if ReconnectBackoffPolicy.is_non_retryable_error(detail):
                await self._queue.put(RealtimeSessionEvent(kind="error", text=f"Doubao auth error: {detail}"))
                return None
            return f"Server session reset ({detail})"

        if frame.message_type == DoubaoBinaryProtocol.MSG_SERVER_AUDIO or frame.event_code == DoubaoEventCode.TTS_RESPONSE:
            self._consecutive_reconnects = 0
            self._server_tts_in_progress = True
            if self._last_direct_tts_text and not self._awaiting_prior_tts_end:
                self._direct_tts_started = True
            if frame.payload:
                await self._queue.put(RealtimeSessionEvent(kind="audioOutputPCM", audio_pcm=frame.payload))
            return None

        ev = frame.event_code
        if ev == DoubaoEventCode.TTS_SENTENCE_START:
            self._server_tts_in_progress = True
            if self._last_direct_tts_text:
                matched_direct = False
                if frame.payload:
                    try:
                        meta = json.loads(frame.payload.decode("utf-8"))
                        if isinstance(meta, dict):
                            tts_type = str(meta.get("tts_type") or "")
                            txt = str(meta.get("text") or "").strip()
                            if tts_type == "chat_tts_text" or (
                                txt and (txt in self._last_direct_tts_text or self._last_direct_tts_text in txt)
                            ):
                                matched_direct = True
                            elif not tts_type and not txt and not self._awaiting_prior_tts_end:
                                matched_direct = True
                    except Exception:
                        if not self._awaiting_prior_tts_end:
                            matched_direct = True
                elif not self._awaiting_prior_tts_end:
                    matched_direct = True
                if matched_direct:
                    self._direct_tts_started = True
                    self._awaiting_prior_tts_end = False
        elif ev == DoubaoEventCode.ASR_INFO:
            self._consecutive_reconnects = 0
            self._latest_asr = ""
            self._asr_final_emitted = False
            self._last_direct_tts_text = ""
            self._direct_tts_started = False
            self._awaiting_prior_tts_end = False
            self._server_tts_in_progress = False
            await self._queue.put(RealtimeSessionEvent(kind="interrupted"))
        elif ev == DoubaoEventCode.ASR_RESPONSE:
            self._consecutive_reconnects = 0
            try:
                root = json.loads(frame.payload.decode("utf-8"))
                results = root.get("results") or []
                if results:
                    first = results[0]
                    text = str(first.get("text") or "").strip()
                    is_interim = bool(first.get("is_interim", True))
                    if text:
                        self._latest_asr = text
                    if not is_interim and self._latest_asr:
                        self._asr_final_emitted = True
                        await self._queue.put(
                            RealtimeSessionEvent(kind="inputTranscript", text=self._latest_asr, is_final=True)
                        )
                        self._latest_asr = ""
            except Exception:
                pass
        elif ev == DoubaoEventCode.ASR_ENDED:
            if not self._asr_final_emitted and self._latest_asr:
                await self._queue.put(
                    RealtimeSessionEvent(kind="inputTranscript", text=self._latest_asr, is_final=True)
                )
            self._latest_asr = ""
            self._asr_final_emitted = False
        elif ev == DoubaoEventCode.CHAT_RESPONSE:
            self._consecutive_reconnects = 0
            try:
                root = json.loads(frame.payload.decode("utf-8"))
                content = str(root.get("content") or "")
                if content:
                    if self._last_direct_tts_text and (
                        content in self._last_direct_tts_text or self._last_direct_tts_text in content
                    ):
                        return None
                    await self._queue.put(
                        RealtimeSessionEvent(kind="outputTranscript", text=content, is_final=False)
                    )
            except Exception:
                pass
        elif ev == DoubaoEventCode.CHAT_ENDED:
            # Never clear `_last_direct_tts_text` on CHAT_ENDED (559): ChatTTSText (500) is pure TTS
            # and finishes on TTS_ENDED (359); trailing prior-turn CHAT_ENDED frames must not wipe it.
            await self._queue.put(RealtimeSessionEvent(kind="turnCompleted"))
        elif ev == DoubaoEventCode.TTS_ENDED:
            self._server_tts_in_progress = False
            if self._last_direct_tts_text:
                if self._direct_tts_started:
                    self._last_direct_tts_text = ""
                    self._direct_tts_started = False
                    self._awaiting_prior_tts_end = False
                else:
                    # Trailing TTS_ENDED from a prior turn arrived before direct TTS started; preserve guard.
                    self._awaiting_prior_tts_end = False
            await self._queue.put(RealtimeSessionEvent(kind="turnCompleted"))
        elif ev in (
            DoubaoEventCode.SESSION_FAILED,
            DoubaoEventCode.CONNECTION_FAILED,
            DoubaoEventCode.SESSION_FINISHED,
            DoubaoEventCode.CONNECTION_FINISHED,
        ):
            if not self._user_disconnected:
                detail = frame.payload.decode("utf-8", errors="replace")
                return f"Session closed ({detail})"
        return None

    async def _attempt_reconnect(self, reason: str) -> None:
        await self._close_socket_only()
        while not self._user_disconnected:
            self._consecutive_reconnects += 1
            delay = self._backoff.delay_for_attempt(self._consecutive_reconnects)
            if delay is None:
                await self._queue.put(RealtimeSessionEvent(kind="error", text=f"Doubao reconnect exhausted: {reason}"))
                await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=reason))
                await self._queue.put(None)
                return
            await self._queue.put(
                RealtimeSessionEvent(
                    kind="reconnecting",
                    attempt=self._consecutive_reconnects,
                    delay_seconds=delay,
                    reason=reason,
                )
            )
            await asyncio.sleep(delay)
            if self._user_disconnected:
                return
            try:
                await self._open_socket_and_handshake()
                return
            except Exception as exc:
                if ReconnectBackoffPolicy.is_non_retryable_error(str(exc)):
                    await self._queue.put(RealtimeSessionEvent(kind="error", text=str(exc)))
                    await self._queue.put(RealtimeSessionEvent(kind="disconnected", reason=str(exc)))
                    await self._queue.put(None)
                    return


class RealtimeSessionFactory:
    @staticmethod
    def make_provider(
        config: ProviderEndpointConfig,
        credential_store: CredentialStore | None = None,
    ) -> GeminiLiveClient | DoubaoRealtimeClient:
        if config.kind == ProviderKind.DOUBAO:
            return DoubaoRealtimeClient(endpoint=config, credential_store=credential_store)
        return GeminiLiveClient(endpoint=config, credential_store=credential_store)
