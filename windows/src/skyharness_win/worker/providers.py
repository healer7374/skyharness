from __future__ import annotations

import asyncio
import base64
import json
import time
from typing import Any, Protocol

import httpx

from ..core.config import (
    DEFAULT_DOUBAO_ARK_BASE_URL,
    CredentialStore,
    KeyringCredentialStore,
    ProviderEndpointConfig,
    ProviderKind,
)
from ..core.geometry import NormalizedPoint
from ..core.models import (
    ControlAction,
    KeyModifier,
    MouseButton,
    WorkerObservation,
    WorkerStepResult,
)


class WorkerModelProvider(Protocol):
    endpoint: ProviderEndpointConfig

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult: ...


class WorkerResponseParser:
    """Builds secure UIA-aware prompts (excluding `is_password` controls) and parses
    structured worker JSON responses across Gemini, Claude, and OpenAI-Compatible models."""

    @staticmethod
    def extract_json_object(raw: str) -> str:
        text = raw.strip()
        start = text.find("{")
        end = text.rfind("}")
        if start != -1 and end != -1 and end >= start:
            return text[start : end + 1]
        return text

    @classmethod
    def parse_step(cls, raw_text: str, latency_ms: int) -> WorkerStepResult:
        cleaned = cls.extract_json_object(raw_text)
        data = json.loads(cleaned)
        if not isinstance(data, dict):
            raise ValueError("Worker response JSON must be an object.")

        action_obj = data.get("action")
        action = cls._parse_action(action_obj) if isinstance(action_obj, dict) else None

        return WorkerStepResult(
            thought=str(data.get("thought") or ""),
            action=action,
            is_completed=bool(data.get("isCompleted", False)),
            summary=str(data["summary"]) if data.get("summary") is not None else None,
            latency_ms=latency_ms,
        )

    @staticmethod
    def _parse_action(raw: dict[str, Any]) -> ControlAction | None:
        # Support both Swift-compatible tagged enum shape ({"click": {...}}) and flat shape ({"kind": "click", ...})
        if "click" in raw and isinstance(raw["click"], dict):
            c = raw["click"]
            pt = c.get("point") or {}
            btn = str(c.get("button", "left")).lower()
            return ControlAction(
                kind="click",
                point=NormalizedPoint(float(pt.get("x", 0)), float(pt.get("y", 0))),
                button=MouseButton(btn) if btn in ("left", "right", "middle") else MouseButton.LEFT,
                click_count=max(1, int(c.get("clickCount", 1))),
                target_hint=c.get("targetHint"),
            )
        if "clickElement" in raw and isinstance(raw["clickElement"], dict):
            c = raw["clickElement"]
            fp = c.get("fallbackPoint")
            fallback = NormalizedPoint(float(fp["x"]), float(fp["y"])) if isinstance(fp, dict) else None
            return ControlAction(
                kind="clickElement",
                element_id=str(c.get("elementID") or ""),
                point=fallback,
                target_hint=c.get("targetHint"),
            )
        if "typeText" in raw and isinstance(raw["typeText"], dict):
            c = raw["typeText"]
            return ControlAction(
                kind="typeText",
                text=str(c.get("text", "")),
                use_clipboard=bool(c.get("useClipboard", True)),
                target_hint=c.get("targetHint"),
            )
        if "keyCombo" in raw and isinstance(raw["keyCombo"], dict):
            c = raw["keyCombo"]
            mods = tuple(
                KeyModifier(m.lower())
                for m in (c.get("modifiers") or [])
                if m.lower() in {km.value for km in KeyModifier}
            )
            return ControlAction(
                kind="keyCombo",
                key=str(c.get("key", "")),
                modifiers=mods,
                target_hint=c.get("targetHint"),
            )
        if "scroll" in raw and isinstance(raw["scroll"], dict):
            c = raw["scroll"]
            pt_raw = c.get("point")
            pt = NormalizedPoint(float(pt_raw["x"]), float(pt_raw["y"])) if isinstance(pt_raw, dict) else None
            return ControlAction(
                kind="scroll",
                point=pt,
                delta_x=int(c.get("deltaX", 0)),
                delta_y=int(c.get("deltaY", 0)),
            )
        if "openApp" in raw and isinstance(raw["openApp"], dict):
            c = raw["openApp"]
            return ControlAction(kind="openApp", app_name=str(c.get("nameOrBundleID") or c.get("name") or ""))
        if "kind" in raw:
            kind = str(raw["kind"])
            pt = NormalizedPoint(float(raw["x"]), float(raw["y"])) if "x" in raw and "y" in raw else None
            return ControlAction(
                kind=kind,
                point=pt,
                element_id=raw.get("elementID"),
                text=raw.get("text"),
                key=raw.get("key"),
                app_name=raw.get("appName"),
                target_hint=raw.get("targetHint"),
            )
        return None

    @staticmethod
    def build_user_prompt(obs: WorkerObservation) -> str:
        lines = [
            f"Goal: {obs.goal}",
            f"Step: {obs.step_index}",
            f"Display: {obs.display_geometry.pixel_width}x{obs.display_geometry.pixel_height} (normalized 0..1000)",
        ]
        if obs.previous_steps:
            lines.append("Previous steps:\n" + "\n".join(obs.previous_steps))
        if obs.steering_notes:
            lines.append("User mid-task steering:\n" + "\n".join(obs.steering_notes))
        if obs.desktop_context:
            lines.append(f"Desktop Context:\n{obs.desktop_context}")
        if obs.uia_snapshot is not None:
            snap = obs.uia_snapshot
            lines.append(
                f"Foreground App: {snap.app_name} ({snap.window_title or 'Untitled'}), UIA nodes: {snap.total_node_count}"
            )
            if snap.root is not None:
                interactive: list[str] = []
                for node in snap.root.flattened():
                    if node.is_password or node.frame is None:
                        continue
                    if node.name or node.automation_id:
                        f = node.frame
                        interactive.append(
                            f'- [{node.id}] {node.control_type} "{node.searchable_label}" '
                            f"({int(f.x)},{int(f.y)},{int(f.width)}x{int(f.height)})"
                        )
                    if len(interactive) >= 40:
                        break
                if interactive:
                    lines.append("Interactive UIA elements:\n" + "\n".join(interactive))

        lines.append(
            "Respond ONLY with valid JSON matching:\n"
            '{"thought":"...","isCompleted":false,"summary":null,"action":<one of the actions below or null when isCompleted=true>}\n'
            "Rules:\n"
            '1. If the goal is a question about what is on the screen/computer, set "isCompleted": true, "action": null, and write a concise natural spoken answer in "summary" (use Simplified Chinese when the goal is Chinese).\n'
            '2. If the user request is incomplete/ambiguous (e.g. "帮我打开" without naming what to open), immediately set "isCompleted": true, "action": null, and ask a brief clarification question in "summary".\n'
            "Supported action formats:\n"
            '- Launch app: {"openApp":{"nameOrBundleID":"抖音"}}\n'
            '- Click UIA element: {"clickElement":{"elementID":"uia-1","fallbackPoint":{"x":500,"y":500},"targetHint":"..."}}\n'
            '- Click coordinate: {"click":{"point":{"x":500,"y":500},"button":"left","clickCount":1,"targetHint":"..."}}\n'
            '- Type text: {"typeText":{"text":"hello","useClipboard":true,"targetHint":"..."}}\n'
            '- Key combo: {"keyCombo":{"key":"enter","modifiers":["control"],"targetHint":"..."}}\n'
            '- Scroll: {"scroll":{"point":{"x":500,"y":500},"deltaX":0,"deltaY":-240}}'
        )
        return "\n\n".join(lines)


class WorkerProviderFactory:
    @staticmethod
    def make_provider(
        config: ProviderEndpointConfig,
        credential_store: CredentialStore | None = None,
    ) -> WorkerModelProvider:
        creds = credential_store or KeyringCredentialStore()
        if config.kind == ProviderKind.GEMINI:
            return GeminiWorkerProvider(config, creds)
        if config.kind == ProviderKind.DOUBAO:
            return OpenAICompatibleWorkerProvider(
                config,
                creds,
                credential_kind=ProviderKind.DOUBAO,
                default_base_url=DEFAULT_DOUBAO_ARK_BASE_URL,
            )
        if config.kind == ProviderKind.ANTHROPIC:
            return AnthropicWorkerProvider(config, creds)
        return OpenAICompatibleWorkerProvider(config, creds)


class WorkerRetryPolicy:
    """Pure, unit-testable retry and fallback policy matching macOS `SkyWorker.WorkerRetryPolicy`."""

    DEFAULT_GEMINI_FALLBACKS: tuple[str, ...] = (
        "gemini-3.5-flash-lite",
        "gemini-3.8-flash",
        "gemini-3.7-flash",
    )

    @staticmethod
    def is_transient_http_status(status_code: int) -> bool:
        return status_code in (429, 502, 503, 504)

    @classmethod
    def should_try_fallback(cls, status_code: int) -> bool:
        return status_code == 404 or cls.is_transient_http_status(status_code)

    @classmethod
    def gemini_candidate_models(
        cls,
        primary: str,
        base_url: str | None = None,
        fallbacks: tuple[str, ...] = DEFAULT_GEMINI_FALLBACKS,
    ) -> list[str]:
        effective = (primary or "").strip() or "gemini-4-hydrogen"
        trimmed_base = (base_url or "").strip().lower()
        is_official = not trimmed_base or "generativelanguage.googleapis.com" in trimmed_base
        if not is_official:
            return [effective]
        ordered = [effective]
        for cand in fallbacks:
            if cand not in ordered:
                ordered.append(cand)
        return ordered

    @staticmethod
    def extract_readable_error(raw_body: str) -> str:
        trimmed = raw_body.strip()
        try:
            root = json.loads(trimmed)
            if isinstance(root, dict):
                err = root.get("error")
                if isinstance(err, dict) and err.get("message"):
                    return str(err["message"])[:200]
                if root.get("message"):
                    return str(root["message"])[:200]
        except Exception:
            pass
        return " ".join(trimmed.split())[:200]


class GeminiWorkerProvider:
    def __init__(self, endpoint: ProviderEndpointConfig, creds: CredentialStore) -> None:
        self.endpoint = endpoint
        self._creds = creds

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        api_key = self._creds.api_key(ProviderKind.GEMINI)
        if not api_key:
            raise RuntimeError("Missing GEMINI_API_KEY.")
        base = (self.endpoint.base_url or "https://generativelanguage.googleapis.com").rstrip("/")

        parts: list[dict[str, Any]] = [{"text": WorkerResponseParser.build_user_prompt(observation)}]
        if observation.screenshot_jpeg:
            parts.append(
                {
                    "inline_data": {
                        "mime_type": "image/jpeg",
                        "data": base64.b64encode(observation.screenshot_jpeg).decode("ascii"),
                    }
                }
            )
        body = {
            "contents": [{"role": "user", "parts": parts}],
            "generationConfig": {"responseMimeType": "application/json"},
        }

        candidates = WorkerRetryPolicy.gemini_candidate_models(self.endpoint.model, self.endpoint.base_url)
        last_error: Exception | None = None

        for idx, candidate_model in enumerate(candidates):
            url = f"{base}/v1beta/models/{candidate_model}:generateContent?key={api_key}"
            max_attempts = 2 if len(candidates) == 1 else 1
            timeout = 12.0 if idx == 0 else 18.0
            for attempt in range(1, max_attempts + 1):
                try:
                    started = time.perf_counter()
                    async with httpx.AsyncClient(timeout=timeout) as client:
                        resp = await client.post(url, json=body)
                    latency_ms = int((time.perf_counter() - started) * 1000)
                    if not (200 <= resp.status_code < 300):
                        msg = WorkerRetryPolicy.extract_readable_error(resp.text)
                        err = RuntimeError(f"Provider HTTP {resp.status_code}: {msg}")
                        if resp.status_code in (401, 403):
                            raise err
                        if attempt < max_attempts and resp.status_code in (502, 503, 504):
                            await asyncio.sleep(0.8)
                            continue
                        last_error = err
                        if WorkerRetryPolicy.should_try_fallback(resp.status_code):
                            break
                        raise err

                    payload = resp.json()
                    text = payload["candidates"][0]["content"]["parts"][0]["text"]
                    step = WorkerResponseParser.parse_step(text, latency_ms)
                    if idx > 0:
                        note = f"[Fallback: {candidate_model}]"
                        step.thought = f"{note} {step.thought}".strip()
                    return step
                except httpx.TimeoutException as exc:
                    last_error = RuntimeError(f"Gemini model {candidate_model} timed out: {exc}")
                    break
                except httpx.NetworkError as exc:
                    last_error = exc
                    break

        raise last_error or RuntimeError("All Gemini worker models are currently unavailable.")


class AnthropicWorkerProvider:
    def __init__(self, endpoint: ProviderEndpointConfig, creds: CredentialStore) -> None:
        self.endpoint = endpoint
        self._creds = creds

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        api_key = self._creds.api_key(ProviderKind.ANTHROPIC)
        if not api_key:
            raise RuntimeError("Missing ANTHROPIC_API_KEY.")
        base = (self.endpoint.base_url or "https://api.anthropic.com").rstrip("/")
        url = f"{base}/v1/messages"

        blocks: list[dict[str, Any]] = []
        if observation.screenshot_jpeg:
            blocks.append(
                {
                    "type": "image",
                    "source": {
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": base64.b64encode(observation.screenshot_jpeg).decode("ascii"),
                    },
                }
            )
        blocks.append({"type": "text", "text": WorkerResponseParser.build_user_prompt(observation)})

        headers = {
            "x-api-key": api_key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        }
        body = {
            "model": self.endpoint.model,
            "max_tokens": 1024,
            "messages": [{"role": "user", "content": blocks}],
        }
        resp: httpx.Response | None = None
        latency_ms = 0
        for attempt in range(1, 3):
            started = time.perf_counter()
            async with httpx.AsyncClient(timeout=30.0) as client:
                resp = await client.post(url, headers=headers, json=body)
            latency_ms = int((time.perf_counter() - started) * 1000)
            if WorkerRetryPolicy.is_transient_http_status(resp.status_code) and attempt < 2:
                await asyncio.sleep(1.0)
                continue
            break
        assert resp is not None
        if not (200 <= resp.status_code < 300):
            raise RuntimeError(
                f"Provider HTTP {resp.status_code}: {WorkerRetryPolicy.extract_readable_error(resp.text)}"
            )
        payload = resp.json()
        text = next(b["text"] for b in payload["content"] if b.get("type") == "text")
        return WorkerResponseParser.parse_step(text, latency_ms)


class OpenAICompatibleWorkerProvider:
    def __init__(
        self,
        endpoint: ProviderEndpointConfig,
        creds: CredentialStore,
        credential_kind: ProviderKind = ProviderKind.OPENAI_COMPATIBLE,
        default_base_url: str = "https://api.openai.com/v1",
    ) -> None:
        self.endpoint = endpoint
        self._creds = creds
        self._credential_kind = credential_kind
        self._default_base_url = default_base_url

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        base = ((self.endpoint.base_url or "").strip() or self._default_base_url).rstrip("/")
        url = f"{base}/chat/completions"
        api_key = self._creds.api_key(self._credential_kind)
        is_local = "localhost" in base or "127.0.0.1" in base
        if not is_local and not api_key:
            raise RuntimeError(f"Missing {self._credential_kind.env_var}.")

        content: list[dict[str, Any]] = [{"type": "text", "text": WorkerResponseParser.build_user_prompt(observation)}]
        if observation.screenshot_jpeg:
            b64 = base64.b64encode(observation.screenshot_jpeg).decode("ascii")
            content.append({"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}})

        headers = {"Content-Type": "application/json"}
        if api_key:
            headers["Authorization"] = f"Bearer {api_key}"

        candidates = [self.endpoint.model.strip()]
        if self._credential_kind == ProviderKind.DOUBAO:
            for fb in (
                "doubao-seed-2-2-turbo-261215",
                "doubao-seed-2-1-pro-260915",
                "doubao-seed-2-1-lite-260915",
                "doubao-seed-2-0-pro-260215",
                "doubao-seed-2-0-lite-260428",
                "doubao-seed-1-6-vision-250815",
                "doubao-seed-1-6-251015",
                "doubao-1-5-thinking-vision-pro-250428",
                "doubao-1-5-ui-tars-250428",
            ):
                if fb not in candidates:
                    candidates.append(fb)

        last_err: Exception | None = None
        for idx, model_id in enumerate(candidates):
            try:
                payload, latency_ms = await self._post_chat(
                    url, headers, model_id, content, include_response_format=True
                )
                text = payload["choices"][0]["message"]["content"]
                step = WorkerResponseParser.parse_step(text, latency_ms)
                if idx > 0:
                    note = f"[Fallback: {model_id}]"
                    step.thought = f"{note} {step.thought}".strip()
                return step
            except RuntimeError as exc:
                last_err = exc
                if self._credential_kind == ProviderKind.DOUBAO and "HTTP 404" in str(exc) and idx + 1 < len(candidates):
                    continue
                raise
        raise last_err or RuntimeError("No accessible model found.")

    async def _post_chat(
        self,
        url: str,
        headers: dict[str, str],
        model_id: str,
        content: list[dict[str, Any]],
        *,
        include_response_format: bool,
        disable_doubao_thinking: bool = True,
    ) -> tuple[dict[str, Any], int]:
        body: dict[str, Any] = {
            "model": model_id,
            "messages": [{"role": "user", "content": content}],
        }
        if include_response_format:
            body["response_format"] = {"type": "json_object"}
        if self._credential_kind == ProviderKind.DOUBAO and disable_doubao_thinking and "seed" in model_id.lower():
            body["thinking"] = {"type": "disabled"}
        resp: httpx.Response | None = None
        latency_ms = 0
        for attempt in range(1, 3):
            started = time.perf_counter()
            async with httpx.AsyncClient(timeout=45.0) as client:
                resp = await client.post(url, headers=headers, json=body)
            latency_ms = int((time.perf_counter() - started) * 1000)
            if WorkerRetryPolicy.is_transient_http_status(resp.status_code) and attempt < 2:
                await asyncio.sleep(1.0)
                continue
            break
        assert resp is not None
        if not (200 <= resp.status_code < 300):
            low = resp.text.lower()
            if resp.status_code == 400 and disable_doubao_thinking and "thinking" in low:
                return await self._post_chat(
                    url,
                    headers,
                    model_id,
                    content,
                    include_response_format=include_response_format,
                    disable_doubao_thinking=False,
                )
            if resp.status_code == 400 and include_response_format and ("response_format" in low or "json_object" in low):
                return await self._post_chat(
                    url,
                    headers,
                    model_id,
                    content,
                    include_response_format=False,
                    disable_doubao_thinking=disable_doubao_thinking,
                )
            raise RuntimeError(
                f"Provider HTTP {resp.status_code}: {WorkerRetryPolicy.extract_readable_error(resp.text)}"
            )
        return resp.json(), latency_ms
