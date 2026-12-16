from __future__ import annotations

import ctypes
import locale
import os
import sys
from enum import Enum


class AppLanguage(str, Enum):
    SYSTEM = "system"
    ZH_HANS = "zh-Hans"
    EN = "en"

    def resolved(self, preferred_locale: str | None = None) -> ResolvedLanguage:
        if self == AppLanguage.ZH_HANS:
            return ResolvedLanguage.ZH_HANS
        if self == AppLanguage.EN:
            return ResolvedLanguage.EN
        loc = (preferred_locale or detect_system_locale()).lower()
        return ResolvedLanguage.ZH_HANS if loc.startswith("zh") else ResolvedLanguage.EN


class ResolvedLanguage(str, Enum):
    ZH_HANS = "zh-Hans"
    EN = "en"


class VoiceLanguagePreference(str, Enum):
    FOLLOW_UI = "followUI"
    AUTO_DETECT = "autoDetect"
    ZH_HANS = "zh-Hans"
    EN = "en"


def detect_system_locale() -> str:
    """Detects Windows/OS UI locale cleanly without relying on deprecated APIs."""
    if sys.platform == "win32":
        try:
            lang_id = ctypes.windll.kernel32.GetUserDefaultUILanguage()
            primary = lang_id & 0x3FF
            if primary == 0x04:  # LANG_CHINESE
                return "zh-Hans"
            return "en"
        except Exception:
            pass
    for env_key in ("LC_ALL", "LANG"):
        val = os.environ.get(env_key, "").strip()
        if val:
            return val
    loc, _ = locale.getlocale()
    return loc or "en"


class L10n:
    """Centralized Windows/cross-platform localization table matching macOS `SkyCore.L10n`."""

    EN: dict[str, str] = {
        "window_title": "SkyHarness for Windows — Control Center",
        "tab_live": "Live & Control",
        "tab_models": "Models & Keys",
        "tab_trace": "Trace Inspector",
        "lang_system": "System",
        "lang_zh": "简体中文",
        "lang_en": "English",
        "voice_follow_ui": "Follow UI Language",
        "voice_auto": "Auto-Match User Speech",
        "voice_zh": "Always Simplified Chinese",
        "voice_en": "Always English",
        "header_hint": "<b>SkyHarness Windows</b> — Ctrl+Space: Live • Right Alt: PTT • Double-Esc: Stop",
        "mode_guide_full": "Guide (Visual Only)",
        "mode_act_full": "Act (Execute)",
        "mode_guide": "Guide",
        "mode_act": "Act",
        "mode_act_dry": "Act (Dry)",
        "trigger_toggle": "Toggle Session",
        "trigger_ptt": "Push-to-Talk",
        "audio_speaker": "Speaker (Echo Gate)",
        "audio_headset": "Headset (Full Duplex)",
        "dry_run": "Dry-Run",
        "btn_live": "Start / Stop Live",
        "btn_hud": "Show / Hide HUD",
        "worker_placeholder": "Enter a multi-step desktop goal to test the async background Worker...",
        "btn_dispatch": "Dispatch Worker",
        "diag_overlay": "1. Overlay Highlight Demo",
        "diag_capture": "2. Privacy Screen Capture",
        "diag_uia": "3. Inspect UIA Tree",
        "diag_gate": "4. High-Risk Gate Demo",
        "diag_overlay_label": "SkyHarness Win32 Click-Through Highlight",
        "diag_arrow_label": "Guide Pointer",
        "last_capture_empty": "Last Capture: Not captured yet",
        "last_uia_empty": "Last UIA Tree: Not inspected yet",
        "lbl_ui_lang": "Interface Language:",
        "lbl_voice_lang": "AI Speech Language:",
        "lbl_live_provider": "Voice Provider:",
        "lbl_live_model": "Live Voice Model:",
        "lbl_doubao_app_id": "Volcengine Speech App ID:",
        "lbl_doubao_speaker": "Doubao Speaker:",
        "lbl_live_url": "Live WebSocket URL:",
        "preset_doubao": "Doubao Full Stack (CN Direct)",
        "preset_gemini": "Gemini Full Stack (Fast)",
        "preset_hybrid": "Gemini Live + Doubao Worker",
        "key_doubao_speech": "Doubao Speech Token (VOLC_SPEECH_ACCESS_KEY)",
        "lbl_worker_provider": "Worker Provider:",
        "lbl_worker_model": "Worker Model ID:",
        "lbl_worker_url": "Worker Base URL:",
        "lbl_diff_threshold": "Frame Diff Threshold (MAD):",
        "lbl_heartbeat": "Static Idle Heartbeat:",
        "btn_reset": "Reset All Settings to Defaults",
        "btn_save": "Save",
        "key_configured": "Configured (Credential Manager / Env)",
        "trace_preview_empty": "Select an event with a snapshot to preview",
        "tray_open": "Open Control Center",
        "tray_live": "Start / Stop Live (Ctrl+Space)",
        "tray_stop": "Emergency Stop (Double-Esc)",
        "tray_quit": "Quit",
        "hud_ready": "Ready — press Ctrl+Space to start",
        "hud_connecting": "Connecting to Live Voice...",
        "hud_listening": "Listening — speak anytime",
        "hud_listening_ptt": "Connected — Hold Right Alt to speak",
        "hud_speaking_ptt": "Speaking (Push-to-Talk)...",
        "hud_interrupted": "Interrupted — listening...",
        "hud_paused_takeover": "Paused — human moved mouse",
        "hud_stopped": "STOPPED",
        "hud_confirm": "Confirm",
        "hud_cancel": "Cancel",
        "hud_mic": "Mic",
        "hud_end": "End",
        "hud_stop": "Stop",
        "phase_standby": "Standby",
        "phase_listening": "Listening",
        "phase_thinking": "Thinking",
        "phase_executing": "Executing",
        "nav_command": "Command",
        "nav_settings": "Settings",
        "nav_traces": "Traces",
        "timeline_header": "Live Intent & Execution Timeline",
        "timeline_clear": "Clear",
        "timeline_empty_title": "Ready for voice or command",
        "timeline_empty_subtitle": "Press Ctrl+Space to speak naturally, or try a quick self-test below.",
        "confirm_banner_title": "High-Risk Action Confirmation",
        "error_dismiss": "Dismiss",
    }

    ZH_HANS: dict[str, str] = {
        "window_title": "SkyHarness Windows — 控制中心",
        "tab_live": "实时控屏与自检",
        "tab_models": "模型与设置",
        "tab_trace": "轨迹回看",
        "lang_system": "跟随系统",
        "lang_zh": "简体中文",
        "lang_en": "English",
        "voice_follow_ui": "跟随界面语言",
        "voice_auto": "自动跟随说话语种",
        "voice_zh": "强制简体中文",
        "voice_en": "强制英文",
        "header_hint": "<b>SkyHarness Windows</b> — Ctrl+Space 开关语音 • 右 Alt 按住说话 • 双击 Esc 急停",
        "mode_guide_full": "引导模式（只画框指路）",
        "mode_act_full": "执行模式（自动操作）",
        "mode_guide": "引导模式",
        "mode_act": "执行模式",
        "mode_act_dry": "执行(预演)",
        "trigger_toggle": "持续对话",
        "trigger_ptt": "按住说话",
        "audio_speaker": "扬声器（回声门控）",
        "audio_headset": "耳机（全双工）",
        "dry_run": "预演模式",
        "btn_live": "开始 / 结束语音",
        "btn_hud": "显示 / 隐藏悬浮胶囊",
        "worker_placeholder": "输入多步桌面目标，测试后台异步 Worker 自动执行...",
        "btn_dispatch": "派发任务",
        "diag_overlay": "1. 画布高亮测试",
        "diag_capture": "2. 隐私截屏测试",
        "diag_uia": "3. UIA 控件树抓取",
        "diag_gate": "4. 高危确认门演示",
        "diag_overlay_label": "SkyHarness Win32 点击穿透高亮框",
        "diag_arrow_label": "视觉指引箭头",
        "last_capture_empty": "最近截屏：尚未截屏",
        "last_uia_empty": "最近控件树：尚未抓取",
        "lbl_ui_lang": "界面语言：",
        "lbl_voice_lang": "AI 语音回复语言：",
        "lbl_live_provider": "实时语音提供商：",
        "lbl_live_model": "实时语音模型：",
        "lbl_doubao_app_id": "火山语音 App ID：",
        "lbl_doubao_speaker": "豆包发音人 (Speaker)：",
        "lbl_live_url": "实时语音 WebSocket URL：",
        "preset_doubao": "豆包全链路（国内直连）",
        "preset_gemini": "Gemini 全链路（快速版）",
        "preset_hybrid": "Gemini 语音 + 豆包视觉",
        "key_doubao_speech": "豆包实时语音 Token (VOLC_SPEECH_ACCESS_KEY)",
        "lbl_worker_provider": "后台模型提供商：",
        "lbl_worker_model": "后台模型 ID：",
        "lbl_worker_url": "后台 Base URL：",
        "lbl_diff_threshold": "帧差分阈值 (MAD)：",
        "lbl_heartbeat": "静止画面补帧间隔：",
        "btn_reset": "恢复全部默认设置",
        "btn_save": "保存",
        "key_configured": "已配置（系统凭据或环境变量）",
        "trace_preview_empty": "点击带有快照的事件即可预览画面或控件树",
        "tray_open": "打开控制中心",
        "tray_live": "开始 / 结束实时语音 (Ctrl+Space)",
        "tray_stop": "紧急停止（双击 Esc）",
        "tray_quit": "退出",
        "hud_ready": "就绪 — 按 Ctrl+Space 开启语音",
        "hud_connecting": "正在连接实时语音...",
        "hud_listening": "聆听中 — 随时开口即可打断",
        "hud_listening_ptt": "已连接 — 按住右 Alt 键说话",
        "hud_speaking_ptt": "正在说话（按住说话模式）...",
        "hud_interrupted": "已打断 — 继续聆听中...",
        "hud_paused_takeover": "已暂停 — 检测到你移动了鼠标",
        "hud_stopped": "已急停",
        "hud_confirm": "确认执行",
        "hud_cancel": "取消",
        "hud_mic": "语音",
        "hud_end": "结束",
        "hud_stop": "停止",
        "phase_standby": "待命",
        "phase_listening": "聆听中",
        "phase_thinking": "思考中",
        "phase_executing": "执行中",
        "nav_command": "指挥台",
        "nav_settings": "模型与设置",
        "nav_traces": "轨迹回看",
        "timeline_header": "实时意图与执行时间轴",
        "timeline_clear": "清空",
        "timeline_empty_title": "随时待命，等你开口或下达指令",
        "timeline_empty_subtitle": "按 Ctrl+Space 开启语音同屏，或在下方输入多步指令、一键体验极光屏幕标注。",
        "confirm_banner_title": "高危操作安全确认",
        "error_dismiss": "忽略",
    }

    @classmethod
    def text(cls, key: str, language: ResolvedLanguage) -> str:
        table = cls.ZH_HANS if language == ResolvedLanguage.ZH_HANS else cls.EN
        return table.get(key, cls.EN.get(key, key))

    @staticmethod
    def language_instruction(
        ui_language: ResolvedLanguage,
        voice_preference: VoiceLanguagePreference,
    ) -> str:
        label_note = (
            "For all on-screen visual annotation labels (highlight_region / draw_arrow), write concise Simplified Chinese labels."
            if ui_language == ResolvedLanguage.ZH_HANS
            else "For all on-screen visual annotation labels (highlight_region / draw_arrow), write concise English labels."
        )
        if voice_preference == VoiceLanguagePreference.FOLLOW_UI:
            speech_note = (
                "Speak naturally and concisely in Simplified Chinese by default unless the user explicitly asks for another language."
                if ui_language == ResolvedLanguage.ZH_HANS
                else "Speak naturally and concisely in English by default unless the user explicitly asks for another language."
            )
        elif voice_preference == VoiceLanguagePreference.AUTO_DETECT:
            speech_note = "Automatically reply in whichever spoken language the user uses in each turn."
        elif voice_preference == VoiceLanguagePreference.ZH_HANS:
            speech_note = "Always reply in natural, concise Simplified Chinese."
        else:
            speech_note = "Always reply in natural, concise English."
        return f"{speech_note} {label_note}"
