import Foundation

public enum OperatingMode: String, Codable, Sendable, CaseIterable {
    /// Observes screen and draws on-screen visual annotations only; never mutates input.
    case guide
    /// Executes desktop actions subject to SafetyPolicyEngine and optional dry-run.
    case act
}

public enum VoiceTriggerMode: String, Codable, Sendable, CaseIterable {
    /// Global hotkey toggles a live continuous voice session with hardware AEC barge-in.
    case toggleSession
    /// Hold hotkey to stream voice input; release to end turn.
    case pushToTalk
}

public enum AudioMonitoringMode: String, Codable, Sendable, CaseIterable {
    /// Speaker output mode (enables echo protection / AEC).
    case speaker
    /// Headphones / headset mode (full-duplex low-threshold barge-in).
    case headset
}

public enum CaptureScope: Codable, Sendable, Equatable, Hashable {
    case activeDisplay
    case display(id: UInt32)
    case window(id: UInt32, title: String)
}

public enum MouseButton: String, Codable, Sendable {
    case left
    case right
    case middle
}

public enum KeyModifier: String, Codable, Sendable, CaseIterable {
    case command
    case option
    case control
    case shift
    case function
}

public enum AnnotationStyle: Codable, Sendable, Equatable {
    case highlight
    case arrow(from: NormalizedPoint)
    case label
    case ripple
}

public struct AnnotationItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var rect: NormalizedRect
    public var style: AnnotationStyle
    public var label: String?
    public var badgeNumber: Int?
    public var colorHex: String
    public var ttlSeconds: TimeInterval?

    public init(
        id: String = UUID().uuidString,
        rect: NormalizedRect,
        style: AnnotationStyle = .highlight,
        label: String? = nil,
        badgeNumber: Int? = nil,
        colorHex: String = "#38BDF8",
        ttlSeconds: TimeInterval? = 4.0
    ) {
        self.id = id
        self.rect = rect
        self.style = style
        self.label = label
        self.badgeNumber = badgeNumber
        self.colorHex = colorHex
        self.ttlSeconds = ttlSeconds
    }
}

/// Lightweight, Codable snapshot of a macOS Accessibility (`AXUIElement`) node.
public struct AXElementNode: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var role: String
    public var subrole: String?
    public var title: String?
    public var descriptionText: String?
    public var valuePreview: String?
    public var frame: NormalizedRect?
    public var isEnabled: Bool
    public var isFocused: Bool
    public var isSecureTextField: Bool
    public var actions: [String]
    public var children: [AXElementNode]

    public init(
        id: String,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        descriptionText: String? = nil,
        valuePreview: String? = nil,
        frame: NormalizedRect? = nil,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        isSecureTextField: Bool = false,
        actions: [String] = [],
        children: [AXElementNode] = []
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.valuePreview = valuePreview
        self.frame = frame
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.isSecureTextField = isSecureTextField
        self.actions = actions
        self.children = children
    }

    public var searchableLabel: String {
        [title, descriptionText, valuePreview, role, subrole]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public func findNode(byID targetID: String) -> AXElementNode? {
        if id == targetID { return self }
        for child in children {
            if let found = child.findNode(byID: targetID) {
                return found
            }
        }
        return nil
    }

    public func flattened() -> [AXElementNode] {
        var result: [AXElementNode] = [self]
        for child in children {
            result.append(contentsOf: child.flattened())
        }
        return result
    }
}

public struct AXWindowSnapshot: Codable, Sendable, Equatable {
    public var appName: String
    public var bundleIdentifier: String?
    public var processID: Int32
    public var windowTitle: String?
    public var capturedAt: Date
    public var root: AXElementNode?
    public var totalNodeCount: Int

    public init(
        appName: String,
        bundleIdentifier: String? = nil,
        processID: Int32,
        windowTitle: String? = nil,
        capturedAt: Date = Date(),
        root: AXElementNode? = nil,
        totalNodeCount: Int = 0
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.windowTitle = windowTitle
        self.capturedAt = capturedAt
        self.root = root
        self.totalNodeCount = totalNodeCount
    }
}

public struct ScreenFrameMetadata: Codable, Sendable, Equatable {
    public var displayGeometry: DisplayGeometry
    public var capturedAt: Date
    public var scope: CaptureScope
    public var excludedBundleIDs: [String]
    public var byteCount: Int

    public init(
        displayGeometry: DisplayGeometry,
        capturedAt: Date = Date(),
        scope: CaptureScope,
        excludedBundleIDs: [String],
        byteCount: Int
    ) {
        self.displayGeometry = displayGeometry
        self.capturedAt = capturedAt
        self.scope = scope
        self.excludedBundleIDs = excludedBundleIDs
        self.byteCount = byteCount
    }
}

public struct CapturedFrame: Sendable {
    public var jpegData: Data
    public var metadata: ScreenFrameMetadata

    public init(jpegData: Data, metadata: ScreenFrameMetadata) {
        self.jpegData = jpegData
        self.metadata = metadata
    }
}

/// Atomic computer-control or overlay action emitted by either the Fast Path or Worker Path.
public enum ControlAction: Codable, Sendable, Equatable {
    case click(point: NormalizedPoint, button: MouseButton = .left, clickCount: Int = 1, targetHint: String? = nil)
    case clickElement(elementID: String, fallbackPoint: NormalizedPoint? = nil, targetHint: String? = nil)
    case typeText(text: String, useClipboard: Bool = true, targetHint: String? = nil)
    case keyCombo(key: String, modifiers: [KeyModifier] = [], targetHint: String? = nil)
    case scroll(point: NormalizedPoint? = nil, deltaX: Int = 0, deltaY: Int)
    case openApp(nameOrBundleID: String)
    case annotate(AnnotationItem)
    case clearAnnotations
    case wait(milliseconds: Int)

    public var isMutatingInput: Bool {
        switch self {
        case .annotate, .clearAnnotations, .wait:
            return false
        case .click, .clickElement, .typeText, .keyCombo, .scroll, .openApp:
            return true
        }
    }

    public var targetPoint: NormalizedPoint? {
        switch self {
        case .click(let point, _, _, _):
            return point
        case .clickElement(_, let fallbackPoint, _):
            return fallbackPoint
        case .scroll(let point, _, _):
            return point
        case .annotate(let item):
            return item.rect.center
        case .typeText, .keyCombo, .openApp, .clearAnnotations, .wait:
            return nil
        }
    }

    public var targetHint: String? {
        switch self {
        case .click(_, _, _, let hint),
             .clickElement(_, _, let hint),
             .typeText(_, _, let hint),
             .keyCombo(_, _, let hint):
            return hint
        case .openApp(let name):
            return name
        case .annotate(let item):
            return item.label
        case .scroll, .clearAnnotations, .wait:
            return nil
        }
    }
}

public enum LiveSessionState: String, Codable, Sendable {
    case idle
    case connecting
    case reconnecting
    case listening
    case speaking
    case executingFastAction
    case runningWorkerTask
    case awaitingConfirmation
    case pausedByTakeover
    case emergencyStopped
}

public enum VoiceVisualPhase: String, Codable, Sendable, Equatable {
    case standby
    case listening
    case thinking
    case executing
}

public extension LiveSessionState {
    /// Maps granular session states into the 4 crisp user-facing visual phases.
    var visualPhase: VoiceVisualPhase {
        switch self {
        case .idle, .pausedByTakeover, .emergencyStopped:
            return .standby
        case .listening:
            return .listening
        case .connecting, .reconnecting, .speaking:
            return .thinking
        case .executingFastAction, .runningWorkerTask, .awaitingConfirmation:
            return .executing
        }
    }
}

public enum TaskRunState: String, Codable, Sendable {
    case queued
    case running
    case awaitingConfirmation
    case completed
    case cancelled
    case failed
}
