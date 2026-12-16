import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import SkyCore
import UniformTypeIdentifiers

public struct ShareableDisplayInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt32 { geometry.displayID }
    public var geometry: DisplayGeometry
    public var isMain: Bool

    public init(geometry: DisplayGeometry, isMain: Bool) {
        self.geometry = geometry
        self.isMain = isMain
    }
}

public struct ShareableWindowInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt32
    public var title: String
    public var appName: String
    public var bundleIdentifier: String?
    public var frame: ScreenRect

    public init(
        id: UInt32,
        title: String,
        appName: String,
        bundleIdentifier: String?,
        frame: ScreenRect
    ) {
        self.id = id
        self.title = title
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.frame = frame
    }
}

public struct ShareableTargets: Sendable {
    public var displays: [ShareableDisplayInfo]
    public var windows: [ShareableWindowInfo]

    public init(displays: [ShareableDisplayInfo], windows: [ShareableWindowInfo]) {
        self.displays = displays
        self.windows = windows
    }
}

public enum SkyVisionError: Error, LocalizedError, Sendable {
    case permissionDenied
    case noDisplayAvailable
    case windowNotFound(UInt32)
    case privacyBlockedWindow(String)
    case imageEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required in System Settings -> Privacy & Security -> Screen Recording."
        case .noDisplayAvailable:
            return "No active display was found for screen capture."
        case .windowNotFound(let id):
            return "Target window (\(id)) is no longer available."
        case .privacyBlockedWindow(let bundle):
            return "Capture blocked because window belongs to privacy-protected app \(bundle)."
        case .imageEncodingFailed:
            return "Failed to encode captured CGImage to JPEG."
        }
    }
}

/// Captures macOS displays and windows via `ScreenCaptureKit` while natively excluding
/// SkyHarness's own overlay windows and privacy-blacklisted apps at the compositor level.
public actor ScreenCaptureService {
    private let selfBundleIdentifier: String?

    public init(selfBundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        self.selfBundleIdentifier = selfBundleIdentifier
    }

    public nonisolated static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public nonisolated static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func listShareableTargets(excluding excludedBundleIDs: [String] = PrivacyConfig.defaultExcludedBundleIDs) async throws -> ShareableTargets {
        guard Self.hasPermission() else {
            throw SkyVisionError.permissionDenied
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedSet = buildExcludedBundleSet(excludedBundleIDs)
        let mainDisplayID = CGMainDisplayID()

        let displays: [ShareableDisplayInfo] = content.displays.map { scDisplay in
            let geometry = Self.geometry(for: scDisplay)
            return ShareableDisplayInfo(
                geometry: geometry,
                isMain: scDisplay.displayID == mainDisplayID
            )
        }

        let windows: [ShareableWindowInfo] = content.windows.compactMap { window in
            guard window.isOnScreen, window.frame.width >= 80, window.frame.height >= 80 else {
                return nil
            }
            let bundle = window.owningApplication?.bundleIdentifier
            if let bundle, excludedSet.contains(bundle) {
                return nil
            }
            let title = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = window.owningApplication?.applicationName ?? "Unknown"
            return ShareableWindowInfo(
                id: window.windowID,
                title: title.isEmpty ? appName : title,
                appName: appName,
                bundleIdentifier: bundle,
                frame: ScreenRect(window.frame)
            )
        }

        return ShareableTargets(displays: displays, windows: windows)
    }

    /// Captures a single privacy-filtered JPEG frame using `SCScreenshotManager`.
    public func captureFrame(
        scope: CaptureScope,
        privacy: PrivacyConfig,
        maxDimension: Int = 1280,
        jpegQuality: Double = 0.72
    ) async throws -> CapturedFrame {
        guard Self.hasPermission() else {
            throw SkyVisionError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedSet = buildExcludedBundleSet(privacy.excludedBundleIDs)
        let excludedApps = content.applications.filter { app in
            excludedSet.contains(app.bundleIdentifier)
        }

        let filter: SCContentFilter
        let geometry: DisplayGeometry

        switch scope {
        case .activeDisplay:
            guard let display = selectActiveDisplay(from: content.displays) else {
                throw SkyVisionError.noDisplayAvailable
            }
            filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            geometry = Self.geometry(for: display)

        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw SkyVisionError.noDisplayAvailable
            }
            filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            geometry = Self.geometry(for: display)

        case .window(let windowID, _):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw SkyVisionError.windowNotFound(windowID)
            }
            if let bundle = window.owningApplication?.bundleIdentifier, excludedSet.contains(bundle) {
                throw SkyVisionError.privacyBlockedWindow(bundle)
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = Self.scaleFactor(for: CGMainDisplayID())
            geometry = DisplayGeometry(
                displayID: CGMainDisplayID(),
                globalFrame: ScreenRect(window.frame),
                scaleFactor: scale
            )
        }

        let config = SCStreamConfiguration()
        let (targetW, targetH) = Self.scaledDimensions(
            pixelWidth: geometry.pixelWidth,
            pixelHeight: geometry.pixelHeight,
            maxDimension: maxDimension
        )
        config.width = targetW
        config.height = targetH
        config.showsCursor = true
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpegData = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
            throw SkyVisionError.imageEncodingFailed
        }

        let metadata = ScreenFrameMetadata(
            displayGeometry: geometry,
            capturedAt: Date(),
            scope: scope,
            excludedBundleIDs: Array(excludedSet).sorted(),
            byteCount: jpegData.count
        )
        return CapturedFrame(jpegData: jpegData, metadata: metadata)
    }

    /// Produces a throttled stream of privacy-filtered JPEG frames with adaptive frame differencing:
    /// emits at `fps` during screen motion, drops to `idleHeartbeatSeconds` when static, and emits
    /// immediately whenever `refreshSignal` is triggered (e.g. user speech or post-action).
    public nonisolated func frameStream(
        scope: CaptureScope,
        privacy: PrivacyConfig,
        fps: Double = 1.0,
        maxDimension: Int = 1024,
        jpegQuality: Double = 0.65,
        changeThreshold: Double = 6.0,
        idleHeartbeatSeconds: Double = 5.0,
        refreshSignal: FrameRefreshSignal? = nil
    ) -> AsyncThrowingStream<CapturedFrame, Error> {
        let clampedFPS = min(max(fps, 0.2), 5.0)
        let intervalNs = UInt64((1.0 / clampedFPS) * 1_000_000_000)

        return AsyncThrowingStream { continuation in
            let task = Task {
                var filter = AdaptiveFrameFilter(
                    changeThreshold: changeThreshold,
                    idleHeartbeatSeconds: idleHeartbeatSeconds
                )
                while !Task.isCancelled {
                    do {
                        let force = await (refreshSignal?.consumePendingRefresh() ?? false)
                        let now = ProcessInfo.processInfo.systemUptime
                        let captured = try await self.captureFrameIfChanged(
                            scope: scope,
                            privacy: privacy,
                            maxDimension: maxDimension,
                            jpegQuality: jpegQuality,
                            filter: &filter,
                            at: now,
                            forceRefresh: force
                        )
                        if let captured {
                            continuation.yield(captured)
                        }
                        try await Task.sleep(nanoseconds: intervalNs)
                    } catch is CancellationError {
                        break
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func captureFrameIfChanged(
        scope: CaptureScope,
        privacy: PrivacyConfig,
        maxDimension: Int,
        jpegQuality: Double,
        filter: inout AdaptiveFrameFilter,
        at timestamp: TimeInterval,
        forceRefresh: Bool
    ) async throws -> CapturedFrame? {
        guard Self.hasPermission() else {
            throw SkyVisionError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedSet = buildExcludedBundleSet(privacy.excludedBundleIDs)
        let excludedApps = content.applications.filter { excludedSet.contains($0.bundleIdentifier) }

        let scFilter: SCContentFilter
        let geometry: DisplayGeometry
        switch scope {
        case .activeDisplay:
            guard let display = selectActiveDisplay(from: content.displays) else {
                throw SkyVisionError.noDisplayAvailable
            }
            scFilter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            geometry = Self.geometry(for: display)
        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw SkyVisionError.noDisplayAvailable
            }
            scFilter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            geometry = Self.geometry(for: display)
        case .window(let windowID, _):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw SkyVisionError.windowNotFound(windowID)
            }
            if let bundle = window.owningApplication?.bundleIdentifier, excludedSet.contains(bundle) {
                throw SkyVisionError.privacyBlockedWindow(bundle)
            }
            scFilter = SCContentFilter(desktopIndependentWindow: window)
            geometry = DisplayGeometry(
                displayID: CGMainDisplayID(),
                globalFrame: ScreenRect(window.frame),
                scaleFactor: Self.scaleFactor(for: CGMainDisplayID())
            )
        }

        let config = SCStreamConfiguration()
        let (targetW, targetH) = Self.scaledDimensions(
            pixelWidth: geometry.pixelWidth,
            pixelHeight: geometry.pixelHeight,
            maxDimension: maxDimension
        )
        config.width = targetW
        config.height = targetH
        config.showsCursor = true
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: scFilter, configuration: config)
        let fingerprint = AdaptiveFrameFilter.grayscaleFingerprint16x16(from: cgImage)
        let decision = filter.evaluate(fingerprint: fingerprint, at: timestamp, forceRefresh: forceRefresh)
        guard decision.shouldEmit else {
            return nil
        }

        guard let jpegData = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
            throw SkyVisionError.imageEncodingFailed
        }

        let metadata = ScreenFrameMetadata(
            displayGeometry: geometry,
            capturedAt: Date(),
            scope: scope,
            excludedBundleIDs: Array(excludedSet).sorted(),
            byteCount: jpegData.count
        )
        return CapturedFrame(jpegData: jpegData, metadata: metadata)
    }

    // MARK: - Helpers

    private func buildExcludedBundleSet(_ configured: [String]) -> Set<String> {
        var set = Set(configured)
        if let selfBundleIdentifier, !selfBundleIdentifier.isEmpty {
            set.insert(selfBundleIdentifier)
        }
        return set
    }

    private func selectActiveDisplay(from displays: [SCDisplay]) -> SCDisplay? {
        if let mousePoint = CGEvent(source: nil)?.location,
           let containing = displays.first(where: { CGDisplayBounds($0.displayID).contains(mousePoint) }) {
            return containing
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private static func geometry(for display: SCDisplay) -> DisplayGeometry {
        let bounds = CGDisplayBounds(display.displayID)
        let scale = scaleFactor(for: display.displayID)
        return DisplayGeometry(
            displayID: display.displayID,
            globalFrame: ScreenRect(bounds),
            scaleFactor: scale
        )
    }

    private static func scaleFactor(for displayID: CGDirectDisplayID) -> Double {
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, let mode = CGDisplayCopyDisplayMode(displayID) else {
            return 2.0
        }
        let scale = Double(mode.pixelWidth) / Double(bounds.width)
        return scale > 0 ? scale : 1.0
    }

    public static func scaledDimensions(
        pixelWidth: Int,
        pixelHeight: Int,
        maxDimension: Int
    ) -> (width: Int, height: Int) {
        let w = max(pixelWidth, 1)
        let h = max(pixelHeight, 1)
        let longest = max(w, h)
        guard longest > maxDimension, maxDimension > 0 else {
            return (w, h)
        }
        let ratio = Double(maxDimension) / Double(longest)
        return (
            max(2, Int((Double(w) * ratio).rounded())),
            max(2, Int((Double(h) * ratio).rounded()))
        )
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.1), 1.0),
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }
}
