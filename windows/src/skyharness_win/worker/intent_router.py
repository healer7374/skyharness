from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class DesktopVoiceIntent:
    kind: str  # "none" | "confirm" | "cancelWorker" | "steerWorker" | "dispatchWorker"
    approved: bool | None = None
    text: str | None = None


class DesktopVoiceIntentRouter:
    """Pure, unit-testable voice intent router matching macOS `SkyWorker.DesktopVoiceIntentRouter`."""

    APPROVE_TOKENS = (
        "确认", "确定", "同意", "可以", "好的", "好", "执行", "继续", "放行",
        "confirm", "yes", "approve", "proceed", "go ahead", "ok",
    )
    DENY_TOKENS = (
        "取消", "不要", "算了", "拒绝", "停止", "别执行", "不行", "不",
        "cancel", "no", "deny", "abort", "don't", "stop",
    )
    CANCEL_WORKER_TOKENS = (
        "停止任务", "取消任务", "别动了", "停下来", "停下", "停止操作", "急停",
        "stop task", "cancel task", "abort task",
    )
    DESKTOP_KEYWORDS = (
        "打开", "启动", "关闭", "关掉", "退出", "最小化", "切换", "点击", "点一下", "按一下", "双击", "右键",
        "输入", "打字", "写一段", "粘贴", "复制", "搜索", "搜一下", "查一下", "滚动", "往上", "往下", "上滑", "下滑", "翻页",
        "播放", "暂停", "下一首", "上一首", "返回", "刷新", "帮我", "给我", "高亮", "指一下", "找到", "发消息", "发邮件",
        "电脑上", "桌面上", "屏幕上", "画面", "当前窗口", "窗口里", "界面", "打开了什么", "有什么东西", "开的什么",
        "看到什么", "看见什么", "能看到", "能看见", "看得见", "写了什么", "显示什么", "显示的是什么", "内容是什么",
        "这是什么", "这个页面", "报错", "读一下", "念一下", "看一下", "看看", "总结一下", "截屏", "截图",
        "open ", "launch ", "click ", "type ", "search ", "scroll ", "close ", "switch to ",
        "what's on my screen", "what is on my screen", "on my screen", "on my computer", "can you see",
        "what window", "highlight ", "show me where",
    )

    @classmethod
    def route(
        cls,
        utterance: str,
        *,
        is_awaiting_confirmation: bool = False,
        is_worker_running: bool = False,
    ) -> DesktopVoiceIntent:
        trimmed = utterance.strip()
        if not trimmed:
            return DesktopVoiceIntent(kind="none")
        normalized = trimmed.lower().strip(" .,!?;:。，！？；：")

        if is_awaiting_confirmation:
            if any(normalized == tok or normalized.startswith(tok) for tok in cls.DENY_TOKENS):
                return DesktopVoiceIntent(kind="confirm", approved=False)
            if any(normalized == tok or normalized.startswith(tok) for tok in cls.APPROVE_TOKENS):
                return DesktopVoiceIntent(kind="confirm", approved=True)

        if is_worker_running:
            if any(tok in normalized for tok in cls.CANCEL_WORKER_TOKENS) or normalized in ("停止", "取消", "stop"):
                return DesktopVoiceIntent(kind="cancelWorker")
            return DesktopVoiceIntent(kind="steerWorker", text=trimmed)

        if any(kw in normalized for kw in cls.DESKTOP_KEYWORDS):
            return DesktopVoiceIntent(kind="dispatchWorker", text=trimmed)

        return DesktopVoiceIntent(kind="none")
