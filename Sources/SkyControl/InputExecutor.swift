import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SkyCore

public enum SkyControlError: Error, LocalizedError, Sendable {
    case accessibilityPermissionDenied
    case unresolvedElement(String)
    case unsupportedKey(String)
    case appLaunchFailed(String)
    case cgEventCreationFailed

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionDenied:
            return "Accessibility permission is required in System Settings -> Privacy & Security -> Accessibility."
        case .unresolvedElement(let id):
            return "Could not resolve AX element '\(id)' or fallback coordinates."
        case .unsupportedKey(let key):
            return "Unsupported virtual key '\(key)'."
        case .appLaunchFailed(let name):
            return "Failed to locate or launch application '\(name)'."
        case .cgEventCreationFailed:
            return "Failed to create synthetic macOS CGEvent."
        }
    }
}

/// Callback hook allowing `InputExecutor` to notify takeover monitors whenever
/// SkyHarness moves the mouse synthetically.
public protocol SyntheticPointerObserver: Sendable {
    func recordSyntheticPointerMove(to globalPoint: CGPoint, at timestamp: TimeInterval) async
}

/// Executes approved atomic desktop actions on macOS via `CGEvent`, `NSPasteboard`, and `NSWorkspace`.
public actor InputExecutor {
    private let syntheticObserver: SyntheticPointerObserver?

    public init(syntheticObserver: SyntheticPointerObserver? = nil) {
        self.syntheticObserver = syntheticObserver
    }

    public func execute(
        _ action: ControlAction,
        displayGeometry: DisplayGeometry,
        axSnapshot: AXWindowSnapshot? = nil
    ) async throws {
        guard AccessibilityInspector.hasPermission(prompt: false) else {
            throw SkyControlError.accessibilityPermissionDenied
        }

        switch action {
        case .click(let point, let button, let clickCount, _):
            let globalPoint = CoordinateMapper.normalizedToGlobalCGPoint(point, in: displayGeometry)
            try await performClick(at: globalPoint, button: button, clickCount: max(clickCount, 1))

        case .clickElement(let elementID, let fallbackPoint, _):
            if let node = axSnapshot?.root?.findNode(byID: elementID),
               let frame = node.frame {
                let globalPoint = CoordinateMapper.normalizedToGlobalCGPoint(frame.center, in: displayGeometry)
                try await performClick(at: globalPoint, button: .left, clickCount: 1)
            } else if let fallbackPoint {
                let globalPoint = CoordinateMapper.normalizedToGlobalCGPoint(fallbackPoint, in: displayGeometry)
                try await performClick(at: globalPoint, button: .left, clickCount: 1)
            } else {
                throw SkyControlError.unresolvedElement(elementID)
            }

        case .typeText(let text, let useClipboard, _):
            if useClipboard {
                try await pasteTextViaClipboard(text)
            } else {
                try typeUnicodeDirect(text)
            }

        case .keyCombo(let key, let modifiers, _):
            try postKeyCombo(key: key, modifiers: modifiers)

        case .scroll(let point, let deltaX, let deltaY):
            if let point {
                let globalPoint = CoordinateMapper.normalizedToGlobalCGPoint(point, in: displayGeometry)
                try await movePointer(to: globalPoint)
            }
            try postScroll(deltaX: Int32(deltaX), deltaY: Int32(deltaY))

        case .openApp(let nameOrBundleID):
            try await openApplication(nameOrBundleID)

        case .wait(let milliseconds):
            let clamped = max(0, min(milliseconds, 10_000))
            try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)

        case .annotate, .clearAnnotations:
            // Handled by SkyOverlay, not OS input driver.
            break
        }
    }

    // MARK: - Pointer & Keyboard Primitives

    private func movePointer(to point: CGPoint) async throws {
        await syntheticObserver?.recordSyntheticPointerMove(to: point, at: ProcessInfo.processInfo.systemUptime)
        guard let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            throw SkyControlError.cgEventCreationFailed
        }
        moveEvent.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: 25_000_000)
    }

    private func performClick(at point: CGPoint, button: MouseButton, clickCount: Int) async throws {
        try await movePointer(to: point)
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }

        for clickIndex in 1...clickCount {
            await syntheticObserver?.recordSyntheticPointerMove(to: point, at: ProcessInfo.processInfo.systemUptime)
            guard let down = CGEvent(
                mouseEventSource: nil,
                mouseType: downType,
                mouseCursorPosition: point,
                mouseButton: cgButton
            ),
            let up = CGEvent(
                mouseEventSource: nil,
                mouseType: upType,
                mouseCursorPosition: point,
                mouseButton: cgButton
            ) else {
                throw SkyControlError.cgEventCreationFailed
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.post(tap: .cghidEventTap)
            try await Task.sleep(nanoseconds: 20_000_000)
            up.post(tap: .cghidEventTap)
            if clickIndex < clickCount {
                try await Task.sleep(nanoseconds: 45_000_000)
            }
        }
    }

    private func pasteTextViaClipboard(_ text: String) async throws {
        let previousString: String? = await MainActor.run {
            let pb = NSPasteboard.general
            let saved = pb.string(forType: .string)
            pb.clearContents()
            pb.setString(text, forType: .string)
            return saved
        }

        try postKeyCombo(key: "v", modifiers: [.command])
        try await Task.sleep(nanoseconds: 90_000_000)

        if let previousString {
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(previousString, forType: .string)
            }
        }
    }

    private func typeUnicodeDirect(_ text: String) throws {
        for scalar in text.utf16 {
            var codeUnit = scalar
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            else {
                throw SkyControlError.cgEventCreationFailed
            }
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postKeyCombo(key: String, modifiers: [KeyModifier]) throws {
        guard let keyCode = Self.virtualKeyCode(for: key) else {
            throw SkyControlError.unsupportedKey(key)
        }
        var flags = CGEventFlags()
        for modifier in modifiers {
            switch modifier {
            case .command: flags.insert(.maskCommand)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            case .shift: flags.insert(.maskShift)
            case .function: flags.insert(.maskSecondaryFn)
            }
        }

        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
        else {
            throw SkyControlError.cgEventCreationFailed
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func postScroll(deltaX: Int32, deltaY: Int32) throws {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            throw SkyControlError.cgEventCreationFailed
        }
        event.post(tap: .cghidEventTap)
    }

    public static let appAliases: [String: [String]] = [
        "邮件": ["Mail", "com.apple.mail"],
        "mail": ["Mail", "com.apple.mail"],
        "日历": ["Calendar", "com.apple.iCal"],
        "备忘录": ["Notes", "com.apple.Notes"],
        "提醒事项": ["Reminders", "com.apple.reminders"],
        "信息": ["Messages", "com.apple.MobileSMS"],
        "照片": ["Photos", "com.apple.Photos"],
        "音乐": ["Music", "com.apple.Music", "NeteaseMusic", "QQMusic"],
        "预览": ["Preview", "com.apple.Preview"],
        "终端": ["Terminal", "com.apple.Terminal"],
        "系统设置": ["System Settings", "com.apple.systempreferences"],
        "设置": ["System Settings", "com.apple.systempreferences"],
        "访达": ["Finder", "com.apple.finder"],
        "浏览器": ["Safari", "com.apple.Safari", "Google Chrome", "com.google.Chrome"],
        "safari": ["Safari", "com.apple.Safari"],
        "safari浏览器": ["Safari", "com.apple.Safari"],
        "哔哩哔哩": ["Bilibili", "bilibili", "tv.danmaku.bili", "com.bilibili.app.mac"],
        "b站": ["Bilibili", "bilibili", "tv.danmaku.bili", "com.bilibili.app.mac"],
        "bilibili": ["Bilibili", "bilibili", "tv.danmaku.bili", "com.bilibili.app.mac"],
        "谷歌": ["Google Chrome", "com.google.Chrome", "Chrome"],
        "谷歌浏览器": ["Google Chrome", "com.google.Chrome", "Chrome"],
        "chrome": ["Google Chrome", "com.google.Chrome", "Chrome"],
        "抖音": ["抖音", "Douyin"],
        "douyin": ["抖音", "Douyin"],
        "微信": ["WeChat", "微信", "com.tencent.xinWeChat"],
        "wechat": ["WeChat", "微信", "com.tencent.xinWeChat"],
        "飞书": ["Lark", "Feishu", "飞书"],
        "钉钉": ["DingTalk", "钉钉"],
        "网易云音乐": ["NeteaseMusic", "com.netease.163music"],
        "qq音乐": ["QQMusic", "com.tencent.QQMusicMac"],
    ]

    /// Expands a spoken or localized app name / bundle identifier (e.g. `"邮件"`, `"谷歌"`, `"哔哩哔哩"`)
    /// into ordered candidate names and bundle IDs for lookup and launch.
    public static func candidateAppIdentifiers(for nameOrBundleID: String) -> [String] {
        let trimmed = nameOrBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var candidates = [trimmed]
        if let mapped = appAliases[trimmed.lowercased()] {
            for item in mapped where !candidates.contains(item) {
                candidates.append(item)
            }
        }
        return candidates
    }

    private func openApplication(_ nameOrBundleID: String) async throws {
        let trimmed = nameOrBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let namesToTry = Self.candidateAppIdentifiers(for: trimmed)
        guard !namesToTry.isEmpty else {
            throw SkyControlError.appLaunchFailed(nameOrBundleID)
        }
        let loweredTargets = Set(namesToTry.map { $0.lowercased() })

        // 1. Check already-running applications first (matching localizedName, bundle basename, or bundleIdentifier).
        let runningMatch: (activatedDirectly: Bool, bundleURL: URL?) = await MainActor.run {
            for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
                let locName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let bundleID = app.bundleIdentifier?.lowercased()
                let bundleBase = app.bundleURL?.deletingPathExtension().lastPathComponent.lowercased()
                let matched = (locName.map { loweredTargets.contains($0) } ?? false)
                    || (bundleID.map { loweredTargets.contains($0) } ?? false)
                    || (bundleBase.map { loweredTargets.contains($0) } ?? false)
                if matched {
                    app.unhide()
                    if let bundleURL = app.bundleURL {
                        return (false, bundleURL)
                    }
                    _ = app.activate(options: [.activateAllWindows])
                    return (true, nil)
                }
            }
            return (false, nil)
        }

        if runningMatch.activatedDirectly {
            return
        }
        if let runningURL = runningMatch.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: runningURL, configuration: config)
            return
        }

        // 2. Resolve installed application bundle URL by bundle ID, direct path, or localized display name.
        let url: URL? = await MainActor.run {
            let workspace = NSWorkspace.shared
            let fm = FileManager.default
            for candidate in namesToTry {
                if let byBundle = workspace.urlForApplication(withBundleIdentifier: candidate) {
                    return byBundle
                }
                let directPaths = [
                    "/Applications/\(candidate).app",
                    NSHomeDirectory() + "/Applications/\(candidate).app",
                    "/System/Applications/\(candidate).app",
                    "/System/Applications/Utilities/\(candidate).app",
                ]
                for path in directPaths where fm.fileExists(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
            }
            let searchDirs = [
                "/Applications",
                NSHomeDirectory() + "/Applications",
                "/System/Applications",
                "/System/Applications/Utilities",
            ]
            for dir in searchDirs {
                if let entries = try? fm.contentsOfDirectory(atPath: dir) {
                    for entry in entries where entry.hasSuffix(".app") {
                        let fullPath = "\(dir)/\(entry)"
                        let base = String(entry.dropLast(4)).lowercased()
                        var display = fm.displayName(atPath: fullPath).lowercased()
                        if display.hasSuffix(".app") {
                            display = String(display.dropLast(4))
                        }
                        if loweredTargets.contains(base) || loweredTargets.contains(display) {
                            return URL(fileURLWithPath: fullPath)
                        }
                    }
                }
            }
            return nil
        }

        if let appURL = url {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return
        }

        // 3. Last-resort `/usr/bin/open -a` fallback (supports Spotlight display names).
        for candidate in namesToTry {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", candidate]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            if (try? proc.run()) != nil {
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    return
                }
            }
        }
        throw SkyControlError.appLaunchFailed(trimmed)
    }

    public static func virtualKeyCode(for key: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return,
            "tab": kVK_Tab, "space": kVK_Space,
            "delete": kVK_Delete, "backspace": kVK_Delete,
            "forwarddelete": kVK_ForwardDelete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "up": kVK_UpArrow, "down": kVK_DownArrow,
            "home": kVK_Home, "end": kVK_End,
            "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
            "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
            "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        ]
        guard let code = map[key.lowercased()] else { return nil }
        return CGKeyCode(code)
    }
}
