import Foundation

/// Action routed from a finalized voice utterance when using an audio-native realtime model
/// (such as Doubao Realtime Dialogue) that delegates vision & GUI control to the Worker model.
public enum DesktopVoiceIntent: Sendable, Equatable {
    case none
    case confirm(Bool)
    case cancelWorker
    case steerWorker(String)
    case dispatchWorker(String)
}

/// Pure, unit-testable router bridging Chinese & English spoken intents to the Vision Worker
/// and high-risk confirmation gate.
public enum DesktopVoiceIntentRouter {
    private static let approveTokens: [String] = [
        "确认", "确定", "同意", "可以", "好的", "好", "执行", "继续", "放行",
        "confirm", "yes", "approve", "proceed", "go ahead", "ok",
    ]

    private static let denyTokens: [String] = [
        "取消", "不要", "算了", "拒绝", "停止", "别执行", "不行", "不",
        "cancel", "no", "deny", "abort", "don't", "stop",
    ]

    private static let cancelWorkerTokens: [String] = [
        "停止任务", "取消任务", "别动了", "停下来", "停下", "停止操作", "急停",
        "stop task", "cancel task", "abort task",
    ]

    private static let desktopActionPrefixesAndKeywords: [String] = [
        // Desktop & app operations
        "打开", "启动", "关闭", "关掉", "退出", "最小化", "切换", "点击", "点一下", "按一下", "双击", "右键",
        "输入", "打字", "写一段", "粘贴", "复制", "搜索", "搜一下", "查一下", "滚动", "往上", "往下", "上滑", "下滑", "翻页",
        "播放", "暂停", "下一首", "上一首", "返回", "刷新", "帮我", "给我", "高亮", "指一下", "找到", "发消息", "发邮件",
        // Screen & computer visual inspection queries
        "电脑上", "桌面上", "屏幕上", "画面", "当前窗口", "窗口里", "界面", "打开了什么", "有什么东西", "开的什么",
        "看到什么", "看见什么", "能看到", "能看见", "看得见", "写了什么", "显示什么", "显示的是什么", "内容是什么",
        "这是什么", "这个页面", "报错", "读一下", "念一下", "看一下", "看看", "总结一下", "截屏", "截图",
        // English equivalents
        "open ", "launch ", "click ", "type ", "search ", "scroll ", "close ", "switch to ",
        "what's on my screen", "what is on my screen", "on my screen", "on my computer", "can you see",
        "what window", "highlight ", "show me where",
    ]

    public static func route(
        utterance rawText: String,
        isAwaitingConfirmation: Bool,
        isWorkerRunning: Bool
    ) -> DesktopVoiceIntent {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        let normalized = trimmed
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))

        if isAwaitingConfirmation {
            if denyTokens.contains(where: { normalized == $0 || normalized.hasPrefix($0) }) {
                return .confirm(false)
            }
            if approveTokens.contains(where: { normalized == $0 || normalized.hasPrefix($0) }) {
                return .confirm(true)
            }
        }

        if isWorkerRunning {
            if cancelWorkerTokens.contains(where: { normalized.contains($0) }) || normalized == "停止" || normalized == "取消" || normalized == "stop" {
                return .cancelWorker
            }
            return .steerWorker(trimmed)
        }

        if desktopActionPrefixesAndKeywords.contains(where: { normalized.contains($0) }) {
            return .dispatchWorker(trimmed)
        }

        return .none
    }
}

/// Pure, unit-testable state machine tracking blind-reply audio/transcript suppression
/// while an audio-only Realtime provider delegates visual inspection or actions to the Worker.
public struct LiveOutputSuppressionState: Sendable, Equatable {
    public private(set) var isSuppressed: Bool

    public init(isSuppressed: Bool = false) {
        self.isSuppressed = isSuppressed
    }

    /// Applies a routed spoken intent and returns `true` when any queued/in-flight live TTS
    /// playback and pending AI transcript should be flushed immediately.
    @discardableResult
    public mutating func applyRoutedIntent(_ intent: DesktopVoiceIntent) -> Bool {
        switch intent {
        case .dispatchWorker, .steerWorker:
            isSuppressed = true
            return true
        case .cancelWorker:
            isSuppressed = false
            return false
        case .none, .confirm:
            return false
        }
    }

    /// Handles a voice barge-in `.interrupted` event: preserves suppression while a Worker task
    /// is actively running so mid-task steering never leaks blind replies.
    public mutating func handleInterrupted(isWorkerRunning: Bool) {
        if !isWorkerRunning {
            isSuppressed = false
        }
    }

    public mutating func reset() {
        isSuppressed = false
    }
}
