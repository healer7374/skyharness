import CoreGraphics
import Foundation

public enum FrameEmissionReason: String, Sendable, Equatable {
    case initial
    case forcedRefresh
    case motionDetected
    case idleHeartbeat
    case skippedStatic
}

public struct FrameFilterDecision: Sendable, Equatable {
    public var shouldEmit: Bool
    public var reason: FrameEmissionReason
    public var meanAbsoluteDiff: Double

    public init(shouldEmit: Bool, reason: FrameEmissionReason, meanAbsoluteDiff: Double) {
        self.shouldEmit = shouldEmit
        self.reason = reason
        self.meanAbsoluteDiff = meanAbsoluteDiff
    }
}

/// Pure, unit-testable adaptive frame differencing filter:
/// - Sends frames at active FPS whenever visual change exceeds `changeThreshold`
/// - Drops down to `idleHeartbeatSeconds` (default 5s) when the screen is static
/// - Immediately forces a frame when `forceRefresh` is requested (speech / post-action)
public struct AdaptiveFrameFilter: Sendable {
    public var changeThreshold: Double
    public var idleHeartbeatSeconds: TimeInterval

    private var lastSentFingerprint: [UInt8]?
    private var lastSentTimestamp: TimeInterval?

    public init(changeThreshold: Double = 6.0, idleHeartbeatSeconds: TimeInterval = 5.0) {
        self.changeThreshold = max(changeThreshold, 0.5)
        self.idleHeartbeatSeconds = max(idleHeartbeatSeconds, 1.0)
    }

    public mutating func evaluate(
        fingerprint: [UInt8],
        at timestamp: TimeInterval,
        forceRefresh: Bool = false
    ) -> FrameFilterDecision {
        guard let previous = lastSentFingerprint, let lastTime = lastSentTimestamp else {
            lastSentFingerprint = fingerprint
            lastSentTimestamp = timestamp
            return FrameFilterDecision(shouldEmit: true, reason: .initial, meanAbsoluteDiff: 255.0)
        }

        let mad = Self.meanAbsoluteDifference(previous, fingerprint)

        if forceRefresh {
            lastSentFingerprint = fingerprint
            lastSentTimestamp = timestamp
            return FrameFilterDecision(shouldEmit: true, reason: .forcedRefresh, meanAbsoluteDiff: mad)
        }

        if mad >= changeThreshold {
            lastSentFingerprint = fingerprint
            lastSentTimestamp = timestamp
            return FrameFilterDecision(shouldEmit: true, reason: .motionDetected, meanAbsoluteDiff: mad)
        }

        if (timestamp - lastTime) >= idleHeartbeatSeconds {
            lastSentFingerprint = fingerprint
            lastSentTimestamp = timestamp
            return FrameFilterDecision(shouldEmit: true, reason: .idleHeartbeat, meanAbsoluteDiff: mad)
        }

        return FrameFilterDecision(shouldEmit: false, reason: .skippedStatic, meanAbsoluteDiff: mad)
    }

    public mutating func reset() {
        lastSentFingerprint = nil
        lastSentTimestamp = nil
    }

    public static func meanAbsoluteDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 255.0 }
        var total = 0
        for i in 0..<count {
            total += abs(Int(lhs[i]) - Int(rhs[i]))
        }
        return Double(total) / Double(count)
    }

    /// Computes a lightweight 16x16 8-bit grayscale fingerprint directly from a `CGImage`.
    public static func grayscaleFingerprint16x16(from image: CGImage) -> [UInt8] {
        let width = 16
        let height = 16
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return pixels
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }
}

/// Thread-safe trigger allowing speech or action execution to request an immediate fresh frame.
public actor FrameRefreshSignal {
    private var pendingForceRefresh = false

    public init() {}

    public func requestImmediateFrame() {
        pendingForceRefresh = true
    }

    public func consumePendingRefresh() -> Bool {
        let val = pendingForceRefresh
        pendingForceRefresh = false
        return val
    }
}
