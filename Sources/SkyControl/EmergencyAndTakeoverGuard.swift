import AppKit
import Carbon.HIToolbox
import Foundation
import SkyCore

/// Pure, unit-testable state machine detecting two `Escape` presses within `intervalSeconds`.
public struct DoubleEscapeDetector: Sendable {
    public var intervalSeconds: TimeInterval
    private var lastEscapeTimestamp: TimeInterval?

    public init(intervalMs: Int = 450) {
        self.intervalSeconds = Double(max(intervalMs, 100)) / 1000.0
    }

    public mutating func registerEscapePress(at timestamp: TimeInterval) -> Bool {
        if let previous = lastEscapeTimestamp, (timestamp - previous) <= intervalSeconds {
            lastEscapeTimestamp = nil
            return true
        }
        lastEscapeTimestamp = timestamp
        return false
    }

    public mutating func reset() {
        lastEscapeTimestamp = nil
    }
}

/// Pure, unit-testable detector that determines whether a pointer move was initiated by
/// a human grabbing the mouse rather than by SkyHarness's own synthetic `CGEvent`.
public struct PhysicalTakeoverDetector: Sendable {
    public var movementThresholdPt: Double
    public var syntheticGraceWindowSeconds: TimeInterval

    private var lastSyntheticPoint: CGPoint?
    private var lastSyntheticTimestamp: TimeInterval?
    private var lastObservedPhysicalPoint: CGPoint?

    public init(
        movementThresholdPt: Double = 48.0,
        syntheticGraceWindowSeconds: TimeInterval = 0.14
    ) {
        self.movementThresholdPt = max(movementThresholdPt, 8.0)
        self.syntheticGraceWindowSeconds = max(syntheticGraceWindowSeconds, 0.02)
    }

    public mutating func recordSyntheticMove(to point: CGPoint, at timestamp: TimeInterval) {
        lastSyntheticPoint = point
        lastSyntheticTimestamp = timestamp
        lastObservedPhysicalPoint = point
    }

    public mutating func observePointerMove(
        to point: CGPoint,
        at timestamp: TimeInterval,
        isAgentExecuting: Bool
    ) -> Bool {
        defer { lastObservedPhysicalPoint = point }
        guard isAgentExecuting else {
            return false
        }

        if let synthTime = lastSyntheticTimestamp,
           (timestamp - synthTime) <= syntheticGraceWindowSeconds,
           let synthPoint = lastSyntheticPoint {
            let distFromSynth = hypot(point.x - synthPoint.x, point.y - synthPoint.y)
            if distFromSynth <= 12.0 {
                return false
            }
        }

        guard let previous = lastObservedPhysicalPoint else {
            return false
        }
        let delta = hypot(point.x - previous.x, point.y - previous.y)
        return delta >= movementThresholdPt
    }

    public mutating func reset() {
        lastSyntheticPoint = nil
        lastSyntheticTimestamp = nil
        lastObservedPhysicalPoint = nil
    }
}

/// Live macOS monitor bridging global double-`Esc` emergency stops and physical mouse takeover
/// detection without requiring elevated kernel/input-monitoring APIs beyond Accessibility.
public actor SafetyInterruptCoordinator: SyntheticPointerObserver {
    private var escapeDetector: DoubleEscapeDetector
    private var takeoverDetector: PhysicalTakeoverDetector
    private var isAgentExecuting: Bool = false

    public init(doubleEscIntervalMs: Int = 450, takeoverThresholdPt: Double = 48.0) {
        self.escapeDetector = DoubleEscapeDetector(intervalMs: doubleEscIntervalMs)
        self.takeoverDetector = PhysicalTakeoverDetector(movementThresholdPt: takeoverThresholdPt)
    }

    public func setAgentExecuting(_ executing: Bool) {
        isAgentExecuting = executing
        if !executing {
            takeoverDetector.reset()
        }
    }

    public func recordSyntheticPointerMove(to globalPoint: CGPoint, at timestamp: TimeInterval) {
        takeoverDetector.recordSyntheticMove(to: globalPoint, at: timestamp)
    }

    public func handleEscapeKeyDown(at timestamp: TimeInterval) -> Bool {
        escapeDetector.registerEscapePress(at: timestamp)
    }

    public func handlePointerMove(to globalPoint: CGPoint, at timestamp: TimeInterval) -> Bool {
        takeoverDetector.observePointerMove(
            to: globalPoint,
            at: timestamp,
            isAgentExecuting: isAgentExecuting
        )
    }
}

/// Installs global and local `NSEvent` monitors on the main actor and forwards events
/// to `SafetyInterruptCoordinator`.
@MainActor
public final class GlobalInterruptMonitor {
    private let coordinator: SafetyInterruptCoordinator
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalMouseMonitor: Any?

    public var onEmergencyStop: (@MainActor @Sendable () -> Void)?
    public var onHumanTakeover: (@MainActor @Sendable () -> Void)?

    public init(coordinator: SafetyInterruptCoordinator) {
        self.coordinator = coordinator
    }

    public func start() {
        stop()

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.processKeyEvent(event)
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.processKeyEvent(event)
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            guard let self else { return }
            let location = CGEvent(source: nil)?.location ?? .zero
            let now = ProcessInfo.processInfo.systemUptime
            let coord = self.coordinator
            Task {
                if await coord.handlePointerMove(to: location, at: now) {
                    await MainActor.run {
                        self.onHumanTakeover?()
                    }
                }
            }
        }
    }

    public func stop() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
    }

    private func processKeyEvent(_ event: NSEvent) {
        guard event.keyCode == UInt16(kVK_Escape) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let coord = coordinator
        Task {
            if await coord.handleEscapeKeyDown(at: now) {
                await MainActor.run {
                    self.onEmergencyStop?()
                }
            }
        }
    }
}
