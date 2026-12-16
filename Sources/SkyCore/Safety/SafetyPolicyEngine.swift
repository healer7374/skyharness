import Foundation

public enum HighRiskCategory: String, Codable, Sendable, Equatable {
    case messaging
    case paymentOrPurchase
    case destructiveFileAction
    case systemSecurity
    case secureField
    case arbitraryExecution
}

public enum SafetyDecision: Codable, Sendable, Equatable {
    case allow
    case downgradeToHighlight(reason: String)
    case requireConfirmation(reason: String, category: HighRiskCategory)
    case block(reason: String)
}

public struct SafetyEvaluationContext: Sendable, Equatable {
    public var mode: OperatingMode
    public var dryRun: Bool
    public var emergencyStopped: Bool
    public var humanTakeoverActive: Bool
    public var targetElement: AXElementNode?
    public var focusedElement: AXElementNode?
    public var activeAppBundleID: String?
    public var spokenIntent: String?

    public init(
        mode: OperatingMode = .act,
        dryRun: Bool = false,
        emergencyStopped: Bool = false,
        humanTakeoverActive: Bool = false,
        targetElement: AXElementNode? = nil,
        focusedElement: AXElementNode? = nil,
        activeAppBundleID: String? = nil,
        spokenIntent: String? = nil
    ) {
        self.mode = mode
        self.dryRun = dryRun
        self.emergencyStopped = emergencyStopped
        self.humanTakeoverActive = humanTakeoverActive
        self.targetElement = targetElement
        self.focusedElement = focusedElement
        self.activeAppBundleID = activeAppBundleID
        self.spokenIntent = spokenIntent
    }
}

/// Deterministic, side-effect-free layered safety engine enforcing:
/// 1. Emergency stop & human mouse takeover locks
/// 2. Guide mode & Dry-run downgrade to highlight-only
/// 3. Hard block on `AXSecureTextField` (password fields)
/// 4. Confirmation gate for high-risk actions (sending, payments, deletion, security settings)
public struct SafetyPolicyEngine: Sendable {
    public static let defaultProtectedBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
    ]

    private let protectedBundleIDs: Set<String>

    public init(protectedBundleIDs: Set<String> = Self.defaultProtectedBundleIDs) {
        self.protectedBundleIDs = protectedBundleIDs
    }

    public func evaluate(
        action: ControlAction,
        context: SafetyEvaluationContext
    ) -> SafetyDecision {
        // 0. Non-mutating annotations & waits are allowed unless emergency stopped.
        if !action.isMutatingInput {
            if context.emergencyStopped, case .annotate = action {
                return .block(reason: "Emergency stop is active.")
            }
            return .allow
        }

        // 1. Emergency stop or physical mouse takeover locks.
        if context.emergencyStopped {
            return .block(reason: "Emergency stop is active; clear stop state before acting.")
        }
        if context.humanTakeoverActive {
            return .block(reason: "Execution paused because human moved the mouse.")
        }

        // 2. Guide mode strictly forbids mutating input and downgrades to on-screen guidance.
        if context.mode == .guide {
            return .downgradeToHighlight(reason: "Guide mode only draws on-screen visual cues.")
        }

        // 3. Hard block on password / secure text inputs or protected credential apps.
        if isSecureTarget(action: action, context: context) {
            return .block(reason: "Password fields and credential managers are strictly protected.")
        }

        // 4. Dry-run previews actions visually without posting OS input events.
        if context.dryRun {
            return .downgradeToHighlight(reason: "Dry-run enabled; highlighting target without executing input.")
        }

        // 5. High-risk confirmation checks.
        if let risk = classifyHighRisk(action: action, context: context) {
            return .requireConfirmation(reason: risk.reason, category: risk.category)
        }

        return .allow
    }

    private func isSecureTarget(action: ControlAction, context: SafetyEvaluationContext) -> Bool {
        if let bundle = context.activeAppBundleID, protectedBundleIDs.contains(bundle) {
            return true
        }
        if let target = context.targetElement,
           target.isSecureTextField || target.role == "AXSecureTextField" || target.subrole == "AXSecureTextField" {
            return true
        }
        if case .typeText = action,
           let focused = context.focusedElement,
           focused.isSecureTextField || focused.role == "AXSecureTextField" || focused.subrole == "AXSecureTextField" {
            return true
        }
        return false
    }

    private func classifyHighRisk(
        action: ControlAction,
        context: SafetyEvaluationContext
    ) -> (category: HighRiskCategory, reason: String)? {
        // Dangerous destructive keyboard shortcuts.
        if case .keyCombo(let key, let modifiers, _) = action {
            let lowerKey = key.lowercased()
            let hasCmd = modifiers.contains(.command)
            if hasCmd && (lowerKey == "delete" || lowerKey == "backspace") {
                return (.destructiveFileAction, "Command+Delete can delete items or empty Trash.")
            }
        }

        // Opening system security / terminal apps.
        if case .openApp(let name) = action {
            let lower = name.lowercased()
            if lower.contains("terminal") || lower.contains("iterm") || lower.contains("warp") {
                return (.arbitraryExecution, "Opening a terminal app requires user confirmation.")
            }
            if lower.contains("system settings") || lower.contains("system preferences") || lower.contains("系统设置") {
                return (.systemSecurity, "Opening System Settings requires user confirmation.")
            }
        }

        // Combine action hint, target element labels, and spoken intent for semantic risk checks.
        let textCorpus = [
            action.targetHint,
            context.targetElement?.searchableLabel,
            context.spokenIntent,
        ]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        guard !textCorpus.isEmpty else { return nil }

        // Only gate click/keyCombo/openApp on semantic risk labels (scrolling/typing draft text is lower risk unless submitting).
        let isSubmissionOrTrigger: Bool = {
            switch action {
            case .click, .clickElement, .openApp:
                return true
            case .keyCombo(let key, _, _):
                let k = key.lowercased()
                return k == "return" || k == "enter" || k == "delete" || k == "backspace"
            case .typeText, .scroll, .annotate, .clearAnnotations, .wait:
                return false
            }
        }()

        guard isSubmissionOrTrigger else { return nil }

        let paymentKeywords = [
            "pay", "purchase", "buy now", "checkout", "place order", "confirm order", "transfer money",
            "支付", "付款", "立即购买", "下单", "结算", "转账",
        ]
        if matchesAny(textCorpus, keywords: paymentKeywords) {
            return (.paymentOrPurchase, "Action appears to initiate a payment, purchase, or financial transfer.")
        }

        let deleteKeywords = [
            "delete", "remove permanently", "empty trash", "erase", "format disk", "uninstall", "destroy",
            "删除", "清空废纸篓", "永久删除", "抹掉", "卸载",
        ]
        if matchesAny(textCorpus, keywords: deleteKeywords) {
            return (.destructiveFileAction, "Action appears to delete or destroy files/data.")
        }

        let messagingKeywords = [
            "send", "publish", "post tweet", "submit form", "reply all",
            "发送", "发布", "提交", "群发",
        ]
        if matchesAny(textCorpus, keywords: messagingKeywords) {
            return (.messaging, "Action appears to send a message, email, or public submission.")
        }

        let securityKeywords = [
            "privacy & security", "accessibility", "screen recording", "grant permission", "allow access",
            "隐私与安全性", "辅助功能", "录屏权限", "授权",
        ]
        if matchesAny(textCorpus, keywords: securityKeywords) {
            return (.systemSecurity, "Action appears to modify system security or privacy permissions.")
        }

        return nil
    }

    private func matchesAny(_ text: String, keywords: [String]) -> Bool {
        for keyword in keywords {
            if keyword.allSatisfy(\.isASCII) {
                // Word-boundary aware match for short ASCII words like "pay" / "send".
                let pattern = "\\b" + NSRegularExpression.escapedPattern(for: keyword) + "\\b"
                if text.range(of: pattern, options: .regularExpression) != nil {
                    return true
                }
            } else if text.contains(keyword) {
                return true
            }
        }
        return false
    }
}
