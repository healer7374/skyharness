from __future__ import annotations

from dataclasses import dataclass

from ..core.models import VoiceVisualPhase


@dataclass(frozen=True)
class SkyThemeTokens:
    """Centralized Windows Design Tokens mirroring macOS `SkyThemeTokens.auroraGlass` 1:1."""

    name: str
    canvas_bg: str
    card_bg: str
    card_hover_bg: str
    hud_bg: str
    input_bg: str
    border_top_highlight: str
    border_subtle: str
    border_strong: str
    aurora_ice: str
    aurora_violet: str
    aurora_cyan: str
    state_standby: str
    state_listening: str
    state_thinking: str
    state_executing: str
    state_success: str
    state_danger: str
    text_primary: str
    text_secondary: str
    text_muted: str
    radius_window: int = 16
    radius_card: int = 14
    radius_control: int = 10
    radius_kbd: int = 6
    motion_fast_ms: int = 180
    motion_standard_ms: int = 240

    def phase_color(self, phase: VoiceVisualPhase) -> str:
        return {
            VoiceVisualPhase.STANDBY: self.state_standby,
            VoiceVisualPhase.LISTENING: self.state_listening,
            VoiceVisualPhase.THINKING: self.state_thinking,
            VoiceVisualPhase.EXECUTING: self.state_executing,
        }[phase]


AURORA_GLASS = SkyThemeTokens(
    name="aurora-glass",
    canvas_bg="#0B0F1A",
    card_bg="rgba(255, 255, 255, 13)",
    card_hover_bg="rgba(255, 255, 255, 22)",
    hud_bg="rgba(11, 15, 26, 222)",
    input_bg="rgba(0, 0, 0, 74)",
    border_top_highlight="rgba(255, 255, 255, 58)",
    border_subtle="rgba(255, 255, 255, 24)",
    border_strong="rgba(255, 255, 255, 46)",
    aurora_ice="#38BDF8",
    aurora_violet="#818CF8",
    aurora_cyan="#22D3EE",
    state_standby="#64748B",
    state_listening="#38BDF8",
    state_thinking="#A78BFA",
    state_executing="#F59E0B",
    state_success="#34D399",
    state_danger="#F43F5E",
    text_primary="#F8FAFC",
    text_secondary="#94A3B8",
    text_muted="#64748B",
)


def build_aurora_qss(t: SkyThemeTokens = AURORA_GLASS) -> str:
    """Generates a cohesive, borderless Aurora Glass QSS stylesheet for PySide6 windows."""
    return f"""
    QMainWindow, QWidget#rootCanvas {{
        background-color: {t.canvas_bg};
        color: {t.text_primary};
        font-family: "Segoe UI", "Microsoft YaHei UI", sans-serif;
        font-size: 12.5px;
    }}
    QFrame#auroraCard {{
        background-color: {t.card_bg};
        border: 1px solid {t.border_subtle};
        border-top: 1px solid {t.border_top_highlight};
        border-radius: {t.radius_card}px;
    }}
    QFrame#confirmBanner {{
        background-color: rgba(245, 158, 11, 34);
        border: 1px solid rgba(245, 158, 11, 140);
        border-radius: {t.radius_card}px;
    }}
    QFrame#errorBanner {{
        background-color: rgba(244, 63, 94, 36);
        border: 1px solid rgba(244, 63, 94, 125);
        border-radius: {t.radius_card}px;
    }}
    QLabel {{
        color: {t.text_primary};
        background: transparent;
    }}
    QLabel#mutedLabel {{
        color: {t.text_secondary};
    }}
    QLabel#kbdCap {{
        color: {t.text_secondary};
        background-color: rgba(255, 255, 255, 18);
        border: 1px solid {t.border_subtle};
        border-top: 1px solid {t.border_top_highlight};
        border-radius: {t.radius_kbd}px;
        padding: 1px 6px;
        font-family: "Cascadia Mono", "Consolas", monospace;
        font-size: 10.5px;
        font-weight: 600;
    }}
    QPushButton {{
        color: {t.text_primary};
        background-color: rgba(255, 255, 255, 20);
        border: 1px solid {t.border_subtle};
        border-radius: {t.radius_control}px;
        padding: 6px 12px;
        font-weight: 600;
    }}
    QPushButton:hover {{
        background-color: rgba(255, 255, 255, 34);
        border: 1px solid {t.border_strong};
    }}
    QPushButton:pressed {{
        background-color: rgba(255, 255, 255, 14);
    }}
    QPushButton#auroraPrimary {{
        color: #060912;
        background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 {t.aurora_ice}, stop:1 {t.aurora_violet});
        border: 1px solid rgba(255, 255, 255, 72);
    }}
    QPushButton#auroraPrimary:hover {{
        background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 {t.aurora_cyan}, stop:1 {t.aurora_ice});
    }}
    QPushButton#auroraDanger {{
        color: #FFFFFF;
        background-color: {t.state_danger};
        border: 1px solid rgba(255, 255, 255, 50);
    }}
    QPushButton#navPill {{
        background: transparent;
        border: none;
        border-radius: 14px;
        padding: 5px 12px;
        color: {t.text_secondary};
    }}
    QPushButton#navPill[active="true"] {{
        background-color: rgba(255, 255, 255, 30);
        border: 1px solid {t.border_top_highlight};
        color: {t.text_primary};
    }}
    QLineEdit, QComboBox, QSpinBox {{
        color: {t.text_primary};
        background-color: {t.input_bg};
        border: 1px solid {t.border_subtle};
        border-radius: 8px;
        padding: 6px 10px;
    }}
    QLineEdit:focus, QComboBox:focus, QSpinBox:focus {{
        border: 1px solid {t.aurora_ice};
    }}
    QListWidget {{
        background: transparent;
        border: none;
        outline: none;
    }}
    QListWidget::item {{
        background-color: rgba(255, 255, 255, 9);
        border: 1px solid rgba(255, 255, 255, 14);
        border-radius: 9px;
        padding: 8px 10px;
        margin-bottom: 5px;
        color: {t.text_primary};
    }}
    QListWidget::item:selected {{
        background-color: rgba(56, 189, 248, 38);
        border: 1px solid rgba(56, 189, 248, 128);
    }}
    QCheckBox {{
        color: {t.text_secondary};
        spacing: 6px;
    }}
    """
