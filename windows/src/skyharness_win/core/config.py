from __future__ import annotations

import json
import os
import sys
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path
from typing import Any, Protocol

import keyring

from .i18n import AppLanguage, L10n, ResolvedLanguage, VoiceLanguagePreference
from .models import AudioMonitoringMode, OperatingMode, VoiceTriggerMode


class ProviderKind(str, Enum):
    GEMINI = "gemini"
    DOUBAO = "doubao"
    ANTHROPIC = "anthropic"
    OPENAI_COMPATIBLE = "openAICompatible"

    @property
    def display_name(self) -> str:
        return {
            ProviderKind.GEMINI: "Google Gemini",
            ProviderKind.DOUBAO: "豆包 (火山引擎)",
            ProviderKind.ANTHROPIC: "Anthropic Claude",
            ProviderKind.OPENAI_COMPATIBLE: "OpenAI-Compatible",
        }[self]

    @property
    def env_var(self) -> str:
        return {
            ProviderKind.GEMINI: "GEMINI_API_KEY",
            ProviderKind.DOUBAO: "ARK_API_KEY",
            ProviderKind.ANTHROPIC: "ANTHROPIC_API_KEY",
            ProviderKind.OPENAI_COMPATIBLE: "OPENAI_API_KEY",
        }[self]


DOUBAO_SPEECH_ACCOUNT = "doubaoSpeech"
DOUBAO_SPEECH_ENV_VAR = "VOLC_SPEECH_ACCESS_KEY"
DEFAULT_DOUBAO_ARK_BASE_URL = "https://ark.cn-beijing.volces.com/api/v3"
DEFAULT_DOUBAO_ARK_MODEL = "doubao-1-5-vision-pro-32k-250115"
DEFAULT_DOUBAO_REALTIME_URL = "wss://openspeech.bytedance.com/api/v3/realtime/dialogue"
DEFAULT_DOUBAO_SPEAKER = "zh_female_vv_jupiter_bigtts"


@dataclass
class ProviderEndpointConfig:
    kind: ProviderKind
    model: str
    base_url: str | None = None
    app_id: str | None = None
    speaker: str | None = None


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
    app_language: AppLanguage = AppLanguage.SYSTEM
    voice_language_preference: VoiceLanguagePreference = VoiceLanguagePreference.FOLLOW_UI
    operating_mode: OperatingMode = OperatingMode.GUIDE
    voice_trigger_mode: VoiceTriggerMode = VoiceTriggerMode.TOGGLE_SESSION
    audio_monitoring_mode: AudioMonitoringMode = AudioMonitoringMode.SPEAKER
    dry_run: bool = False
    live_provider: ProviderEndpointConfig = field(
        default_factory=lambda: ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-4-live",
            base_url=None,
        )
    )
    worker_provider: ProviderEndpointConfig = field(
        default_factory=lambda: ProviderEndpointConfig(
            kind=ProviderKind.GEMINI,
            model="gemini-4-hydrogen",
            base_url=None,
        )
    )
    privacy: PrivacyConfig = field(default_factory=PrivacyConfig)
    trace_enabled: bool = True
    double_esc_interval_ms: int = 450
    takeover_move_threshold_px: float = 48.0
    frame_diff_threshold: float = 6.0
    idle_heartbeat_seconds: float = 5.0

    def to_dict(self) -> dict[str, Any]:
        return {
            "appLanguage": self.app_language.value,
            "voiceLanguagePreference": self.voice_language_preference.value,
            "operatingMode": self.operating_mode.value,
            "voiceTriggerMode": self.voice_trigger_mode.value,
            "audioMonitoringMode": self.audio_monitoring_mode.value,
            "dryRun": self.dry_run,
            "liveProvider": {
                "kind": self.live_provider.kind.value,
                "model": self.live_provider.model,
                "baseURL": self.live_provider.base_url,
                "appID": self.live_provider.app_id,
                "speaker": self.live_provider.speaker,
            },
            "workerProvider": {
                "kind": self.worker_provider.kind.value,
                "model": self.worker_provider.model,
                "baseURL": self.worker_provider.base_url,
                "appID": self.worker_provider.app_id,
                "speaker": self.worker_provider.speaker,
            },
            "privacy": {
                "excludedProcesses": list(self.privacy.excluded_processes),
                "monitorIndex": self.privacy.monitor_index,
            },
            "traceEnabled": self.trace_enabled,
            "doubleEscIntervalMs": self.double_esc_interval_ms,
            "takeoverMoveThresholdPx": self.takeover_move_threshold_px,
            "frameDiffThreshold": self.frame_diff_threshold,
            "idleHeartbeatSeconds": self.idle_heartbeat_seconds,
        }

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> SkyConfig:
        defaults = cls()
        try:
            app_lang = AppLanguage(raw.get("appLanguage", defaults.app_language.value))
        except ValueError:
            app_lang = defaults.app_language
        try:
            voice_pref = VoiceLanguagePreference(
                raw.get("voiceLanguagePreference", defaults.voice_language_preference.value)
            )
        except ValueError:
            voice_pref = defaults.voice_language_preference
        try:
            op_mode = OperatingMode(raw.get("operatingMode", defaults.operating_mode.value))
        except ValueError:
            op_mode = defaults.operating_mode
        try:
            trig = VoiceTriggerMode(raw.get("voiceTriggerMode", defaults.voice_trigger_mode.value))
        except ValueError:
            trig = defaults.voice_trigger_mode
        try:
            audio_mode = AudioMonitoringMode(raw.get("audioMonitoringMode", defaults.audio_monitoring_mode.value))
        except ValueError:
            audio_mode = defaults.audio_monitoring_mode

        lp_raw = raw.get("liveProvider") or {}
        wp_raw = raw.get("workerProvider") or {}
        priv_raw = raw.get("privacy") or {}

        live_provider = ProviderEndpointConfig(
            kind=ProviderKind(lp_raw.get("kind", defaults.live_provider.kind.value)),
            model=str(lp_raw.get("model") or defaults.live_provider.model),
            base_url=lp_raw.get("baseURL"),
            app_id=lp_raw.get("appID"),
            speaker=lp_raw.get("speaker"),
        )
        worker_provider = ProviderEndpointConfig(
            kind=ProviderKind(wp_raw.get("kind", defaults.worker_provider.kind.value)),
            model=str(wp_raw.get("model") or defaults.worker_provider.model),
            base_url=wp_raw.get("baseURL"),
            app_id=wp_raw.get("appID"),
            speaker=wp_raw.get("speaker"),
        )
        privacy = PrivacyConfig(
            excluded_processes=list(priv_raw.get("excludedProcesses") or defaults.privacy.excluded_processes),
            monitor_index=int(priv_raw.get("monitorIndex", defaults.privacy.monitor_index)),
        )
        return cls(
            app_language=app_lang,
            voice_language_preference=voice_pref,
            operating_mode=op_mode,
            voice_trigger_mode=trig,
            audio_monitoring_mode=audio_mode,
            dry_run=bool(raw.get("dryRun", defaults.dry_run)),
            live_provider=live_provider,
            worker_provider=worker_provider,
            privacy=privacy,
            trace_enabled=bool(raw.get("traceEnabled", defaults.trace_enabled)),
            double_esc_interval_ms=int(raw.get("doubleEscIntervalMs", defaults.double_esc_interval_ms)),
            takeover_move_threshold_px=float(raw.get("takeoverMoveThresholdPx", defaults.takeover_move_threshold_px)),
            frame_diff_threshold=float(raw.get("frameDiffThreshold", defaults.frame_diff_threshold)),
            idle_heartbeat_seconds=float(raw.get("idleHeartbeatSeconds", defaults.idle_heartbeat_seconds)),
        )


class ConfigStore:
    """Persists non-secret `SkyConfig` JSON to `%LOCALAPPDATA%\\SkyHarness\\config.json`.
    API keys remain exclusively in Windows Credential Manager / environment variables."""

    def __init__(self, file_path: Path | None = None) -> None:
        self.file_path = file_path or self.default_file_path()

    @staticmethod
    def default_file_path() -> Path:
        if sys.platform == "win32":
            base = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local"))
            return base / "SkyHarness" / "config.json"
        return Path.home() / "Library" / "Application Support" / "SkyHarness" / "config.json"

    def load(self) -> SkyConfig:
        if not self.file_path.exists():
            return SkyConfig()
        try:
            raw = json.loads(self.file_path.read_text(encoding="utf-8"))
            return SkyConfig.from_dict(raw) if isinstance(raw, dict) else SkyConfig()
        except Exception:
            return SkyConfig()

    def save(self, config: SkyConfig) -> None:
        self.file_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.file_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(config.to_dict(), indent=2, sort_keys=True), encoding="utf-8")
        tmp.replace(self.file_path)

    def reset(self) -> None:
        if self.file_path.exists():
            self.file_path.unlink()


class CredentialStore(Protocol):
    def api_key(self, provider: ProviderKind) -> str | None: ...
    def save_api_key(self, key: str, provider: ProviderKind) -> None: ...
    def delete_api_key(self, provider: ProviderKind) -> None: ...
    def secret(self, account: str, env_var: str) -> str | None: ...
    def save_secret(self, value: str, account: str) -> None: ...
    def delete_secret(self, account: str) -> None: ...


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
        return self.secret(provider.value, provider.env_var)

    def save_api_key(self, key: str, provider: ProviderKind) -> None:
        self.save_secret(key, provider.value)

    def delete_api_key(self, provider: ProviderKind) -> None:
        self.delete_secret(provider.value)

    def secret(self, account: str, env_var: str) -> str | None:
        env_val = self._env.get(env_var, "").strip()
        if env_val:
            return env_val
        try:
            stored = keyring.get_password(self._service, account)
            return stored.strip() if stored and stored.strip() else None
        except Exception:
            return None

    def save_secret(self, value: str, account: str) -> None:
        keyring.set_password(self._service, account, value.strip())

    def delete_secret(self, account: str) -> None:
        try:
            keyring.delete_password(self._service, account)
        except keyring.errors.PasswordDeleteError:
            pass
