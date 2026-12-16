from __future__ import annotations

import base64
import json
import time
from typing import Any, Protocol

import httpx

from ..core.config import CredentialStore, KeyringCredentialStore, ProviderEndpointConfig, ProviderKind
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
            '{"thought":"...","isCompleted":false,"summary":null,'
            '"action":{"clickElement":{"elementID":"uia-1","fallbackPoint":{"x":500,"y":500},"targetHint":"..."}}}'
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
        if config.kind == ProviderKind.ANTHROPIC:
            return AnthropicWorkerProvider(config, creds)
        return OpenAICompatibleWorkerProvider(config, creds)


class GeminiWorkerProvider:
    def __init__(self, endpoint: ProviderEndpointConfig, creds: CredentialStore) -> None:
        self.endpoint = endpoint
        self._creds = creds

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        api_key = self._creds.api_key(ProviderKind.GEMINI)
        if not api_key:
            raise RuntimeError("Missing GEMINI_API_KEY.")
        base = (self.endpoint.base_url or "https://generativelanguage.googleapis.com").rstrip("/")
        url = f"{base}/v1beta/models/{self.endpoint.model}:generateContent?key={api_key}"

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
        started = time.perf_counter()
        async with httpx.AsyncClient(timeout=45.0) as client:
            resp = await client.post(url, json=body)
            resp.raise_for_status()
            payload = resp.json()
        latency_ms = int((time.perf_counter() - started) * 1000)
        text = payload["candidates"][0]["content"]["parts"][0]["text"]
        return WorkerResponseParser.parse_step(text, latency_ms)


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
        started = time.perf_counter()
        async with httpx.AsyncClient(timeout=45.0) as client:
            resp = await client.post(url, headers=headers, json=body)
            resp.raise_for_status()
            payload = resp.json()
        latency_ms = int((time.perf_counter() - started) * 1000)
        text = next(b["text"] for b in payload["content"] if b.get("type") == "text")
        return WorkerResponseParser.parse_step(text, latency_ms)


class OpenAICompatibleWorkerProvider:
    def __init__(self, endpoint: ProviderEndpointConfig, creds: CredentialStore) -> None:
        self.endpoint = endpoint
        self._creds = creds

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        base = (self.endpoint.base_url or "https://api.openai.com/v1").rstrip("/")
        url = f"{base}/chat/completions"
        api_key = self._creds.api_key(ProviderKind.OPENAI_COMPATIBLE)
        is_local = "localhost" in base or "127.0.0.1" in base
        if not is_local and not api_key:
            raise RuntimeError("Missing OPENAI_API_KEY.")

        content: list[dict[str, Any]] = [{"type": "text", "text": WorkerResponseParser.build_user_prompt(observation)}]
        if observation.screenshot_jpeg:
            b64 = base64.b64encode(observation.screenshot_jpeg).decode("ascii")
            content.append({"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}})

        headers = {"Content-Type": "application/json"}
        if api_key:
            headers["Authorization"] = f"Bearer {api_key}"

        body = {
            "model": self.endpoint.model,
            "response_format": {"type": "json_object"},
            "messages": [{"role": "user", "content": content}],
        }
        started = time.perf_counter()
        async with httpx.AsyncClient(timeout=45.0) as client:
            resp = await client.post(url, headers=headers, json=body)
            resp.raise_for_status()
            payload = resp.json()
        latency_ms = int((time.perf_counter() - started) * 1000)
        text = payload["choices"][0]["message"]["content"]
        return WorkerResponseParser.parse_step(text, latency_ms)
