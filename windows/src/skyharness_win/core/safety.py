from __future__ import annotations

import re
from dataclasses import dataclass
from enum import Enum

from .models import ControlAction, KeyModifier, OperatingMode, UIElementNode


class HighRiskCategory(str, Enum):
    MESSAGING = "messaging"
    PAYMENT_OR_PURCHASE = "paymentOrPurchase"
    DESTRUCTIVE_FILE_ACTION = "destructiveFileAction"
    SYSTEM_SECURITY = "systemSecurity"
    SECURE_FIELD = "secureField"
    ARBITRARY_EXECUTION = "arbitraryExecution"


@dataclass(frozen=True)
class SafetyDecision:
    verdict: str  # allow, downgradeToHighlight, requireConfirmation, block
    reason: str | None = None
    category: HighRiskCategory | None = None

    @classmethod
    def allow(cls) -> SafetyDecision:
        return cls("allow")

    @classmethod
    def downgrade_to_highlight(cls, reason: str) -> SafetyDecision:
        return cls("downgradeToHighlight", reason=reason)

    @classmethod
    def require_confirmation(cls, reason: str, category: HighRiskCategory) -> SafetyDecision:
        return cls("requireConfirmation", reason=reason, category=category)

    @classmethod
    def block(cls, reason: str) -> SafetyDecision:
        return cls("block", reason=reason)


@dataclass
class SafetyEvaluationContext:
    mode: OperatingMode = OperatingMode.ACT
    dry_run: bool = False
    emergency_stopped: bool = False
    human_takeover_active: bool = False
    target_element: UIElementNode | None = None
    focused_element: UIElementNode | None = None
    active_process_name: str | None = None
    spoken_intent: str | None = None


class SafetyPolicyEngine:
    """Deterministic layered safety engine matching macOS SkyCore.SafetyPolicyEngine 1:1."""

    DEFAULT_PROTECTED_PROCESSES: frozenset[str] = frozenset(
        {
            "1password.exe",
            "bitwarden.exe",
            "keepassxc.exe",
            "keepass.exe",
            "credentialuibroker.exe",
            "consent.exe",
            "sechealthui.exe",
        }
    )

    def __init__(self, protected_processes: frozenset[str] | None = None) -> None:
        base = protected_processes if protected_processes is not None else self.DEFAULT_PROTECTED_PROCESSES
        self._protected = frozenset(p.lower() for p in base)

    def evaluate(self, action: ControlAction, context: SafetyEvaluationContext) -> SafetyDecision:
        if not action.is_mutating_input:
            if context.emergency_stopped and action.kind == "annotate":
                return SafetyDecision.block("Emergency stop is active.")
            return SafetyDecision.allow()

        if context.emergency_stopped:
            return SafetyDecision.block("Emergency stop is active; clear stop state before acting.")
        if context.human_takeover_active:
            return SafetyDecision.block("Execution paused because human moved the mouse.")

        if context.mode == OperatingMode.GUIDE:
            return SafetyDecision.downgrade_to_highlight("Guide mode only draws on-screen visual cues.")

        if self._is_secure_target(action, context):
            return SafetyDecision.block("Password fields and credential managers are strictly protected.")

        if context.dry_run:
            return SafetyDecision.downgrade_to_highlight("Dry-run enabled; highlighting target without executing input.")

        risk = self._classify_high_risk(action, context)
        if risk is not None:
            return SafetyDecision.require_confirmation(reason=risk[1], category=risk[0])

        return SafetyDecision.allow()

    def _is_secure_target(self, action: ControlAction, context: SafetyEvaluationContext) -> bool:
        if context.active_process_name and context.active_process_name.lower() in self._protected:
            return True
        if context.target_element and context.target_element.is_password:
            return True
        if action.kind == "typeText" and context.focused_element and context.focused_element.is_password:
            return True
        return False

    def _classify_high_risk(
        self,
        action: ControlAction,
        context: SafetyEvaluationContext,
    ) -> tuple[HighRiskCategory, str] | None:
        if action.kind == "keyCombo" and action.key:
            lk = action.key.lower()
            mods = set(action.modifiers)
            if lk in {"delete", "del", "backspace"} and (KeyModifier.SHIFT in mods or KeyModifier.CONTROL in mods):
                return (
                    HighRiskCategory.DESTRUCTIVE_FILE_ACTION,
                    "Shift/Ctrl+Delete can permanently delete items.",
                )
            if lk == "f4" and KeyModifier.ALT in mods:
                return (HighRiskCategory.DESTRUCTIVE_FILE_ACTION, "Alt+F4 closes the active application.")

        if action.kind == "openApp" and action.app_name:
            lower = action.app_name.lower()
            if any(tok in lower for tok in ("powershell", "cmd", "wt.exe", "windows terminal", "regedit")):
                return (HighRiskCategory.ARBITRARY_EXECUTION, "Opening a shell or registry tool requires confirmation.")
            if any(tok in lower for tok in ("ms-settings", "control panel", "settings", "系统设置", "控制面板")):
                return (HighRiskCategory.SYSTEM_SECURITY, "Opening Windows Settings requires confirmation.")

        corpus = " ".join(
            s.lower()
            for s in (
                action.target_hint,
                context.target_element.searchable_label if context.target_element else None,
                context.spoken_intent,
            )
            if s
        )
        if not corpus:
            return None

        is_trigger = action.kind in {"click", "clickElement", "openApp"} or (
            action.kind == "keyCombo"
            and (action.key or "").lower() in {"return", "enter", "delete", "del", "backspace"}
        )
        if not is_trigger:
            return None

        payment_keywords = (
            "pay", "purchase", "buy now", "checkout", "place order", "confirm order", "transfer money",
            "支付", "付款", "立即购买", "下单", "结算", "转账",
        )
        if self._matches_any(corpus, payment_keywords):
            return (HighRiskCategory.PAYMENT_OR_PURCHASE, "Action appears to initiate a payment or purchase.")

        delete_keywords = (
            "delete", "remove permanently", "empty recycle bin", "erase", "format", "uninstall", "destroy",
            "删除", "清空回收站", "永久删除", "格式化", "卸载",
        )
        if self._matches_any(corpus, delete_keywords):
            return (HighRiskCategory.DESTRUCTIVE_FILE_ACTION, "Action appears to delete or destroy files/data.")

        messaging_keywords = (
            "send", "publish", "post tweet", "submit form", "reply all",
            "发送", "发布", "提交", "群发",
        )
        if self._matches_any(corpus, messaging_keywords):
            return (HighRiskCategory.MESSAGING, "Action appears to send a message, email, or public submission.")

        security_keywords = (
            "windows security", "firewall", "administrator", "grant permission", "allow access",
            "隐私", "防火墙", "管理员", "授权",
        )
        if self._matches_any(corpus, security_keywords):
            return (HighRiskCategory.SYSTEM_SECURITY, "Action appears to modify system security settings.")

        return None

    @staticmethod
    def _matches_any(text: str, keywords: tuple[str, ...]) -> bool:
        for kw in keywords:
            if kw.isascii():
                if re.search(rf"\b{re.escape(kw)}\b", text):
                    return True
            elif kw in text:
                return True
        return False
