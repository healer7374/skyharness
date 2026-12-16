from __future__ import annotations

import os
from dataclasses import dataclass, field
from enum import Enum
from typing import Protocol

import keyring

from .models import OperatingMode, VoiceTriggerMode


class ProviderKind(str, Enum):
    GEMINI = "gemini"
    ANTHROPIC = "anthropic"
    OPENAI_COMPATIBLE = "openAICompatible"

    @property
    def display_name(self) -> str:
        return {
            ProviderKind.GEMINI: "Google Gemini",
            ProviderKind.ANTHROPIC: "Anthropic Claude",
            ProviderKind.OPENAI_COMPATIBLE: "OpenAI-Compatible",
        }[self]

    @property
    def env_var(self) -> str:
        return {
            ProviderKind.GEMINI: "GEMINI_API_KEY",
            ProviderKind.ANTHROPIC: "ANTHROPIC_API_KEY",
            ProviderKind.OPENAI_COMPATIBLE: "OPENAI_API_KEY",
        }[self]


@dataclass
class ProviderEndpointConfig:
    kind: ProviderKind
    model: str
    base_url: str | None = None


@dataclass
class PrivacyConfig:
    excluded_processes: list[str] = field(
        default_factory=lambda: [
            "1Password.exe",
            "Bitwarden.exe",
            "KeePassXC.exe",
            "KeePass.exe",
            "CredentialUIBroker.exe",
            "SecHealthUI.exe",
        ]
    )
    monitor_index: int = 1  # mss 1-based primary monitor; 0 = all virtual monitors
    pinned_window_hwnd: int | None = None


@dataclass
class SkyConfig:
    operating_mode: OperatingMode = OperatingMode.GUIDE
    voice_trigger_mode: VoiceTriggerMode = VoiceTriggerMode.TOGGLE_SESSION
    dry_run: bool = False
    live_provider: ProviderEndpointConfig = field(
        default_factory=lambda: ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-2.5-flash-native-audio-preview",
            base_url=None,
        )
    )
    worker_provider: ProviderEndpointConfig = field(
        default_factory=lambda: ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-2.5-pro",
            base_url=None,
        )
    )
    privacy: PrivacyConfig = field(default_factory=PrivacyConfig)
    trace_enabled: bool = True
    double_esc_interval_ms: int = 450
    takeover_move_threshold_px: float = 48.0


class CredentialStore(Protocol):
    def api_key(self, provider: ProviderKind) -> str | None: ...
    def save_api_key(self, key: str, provider: ProviderKind) -> None: ...
    def delete_api_key(self, provider: ProviderKind) -> None: ...


class KeyringCredentialStore:
    """Reads API keys from environment variables first, falling back to Windows Credential Manager
    (via `keyring`)."""

    def __init__(
        self,
        service: str = "com.skyharness.credentials",
        env: dict[str, str] | None = None,
    ) -> None:
        self._service = service
        self._env = env if env is not None else dict(os.environ)

    def api_key(self, provider: ProviderKind) -> str | None:
        env_val = self._env.get(provider.env_var, "").strip()
        if env_val:
            return env_val
        try:
            stored = keyring.get_password(self._service, provider.value)
            return stored.strip() if stored and stored.strip() else None
        except Exception:
            return None

    def save_api_key(self, key: str, provider: ProviderKind) -> None:
        keyring.set_password(self._service, provider.value, key.strip())

    def delete_api_key(self, provider: ProviderKind) -> None:
        try:
            keyring.delete_password(self._service, provider.value)
        except keyring.errors.PasswordDeleteError:
            pass
