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
        "打开", "启动", "关闭", "关掉", "退出", "切换", "点击", "点一下", "双击", "右键",
        "输入", "打字", "粘贴", "搜索", "搜一下", "查一下", "滚动", "上滑", "下滑", "翻页",
        "截屏", "截图", "看看屏幕", "屏幕上", "帮我", "给我", "高亮", "指一下", "找到", "发消息", "发邮件",
        "open ", "launch ", "click ", "type ", "search ", "scroll ", "close ", "switch to ",
        "what's on my screen", "on my screen", "highlight ", "show me where",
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
