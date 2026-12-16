import CoreGraphics
import Foundation

/// A point in unified model-facing normalized coordinates `[0, 1000]`
/// where `(0, 0)` is the top-left of the captured region and `(1000, 1000)` is bottom-right.
public struct NormalizedPoint: Codable, Sendable, Equatable, Hashable {
    public static let scale: Double = 1000.0

    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), Self.scale)
        self.y = min(max(y, 0.0), Self.scale)
    }
}

/// A rectangle in unified `[0, 1000]` normalized coordinates (top-left origin).
public struct NormalizedRect: Codable, Sendable, Equatable, Hashable {
    public static let scale: Double = 1000.0

    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let clampedX = min(max(x, 0.0), Self.scale)
        let clampedY = min(max(y, 0.0), Self.scale)
        self.x = clampedX
        self.y = clampedY
        self.width = min(max(width, 0.0), Self.scale - clampedX)
        self.height = min(max(height, 0.0), Self.scale - clampedY)
    }

    public var center: NormalizedPoint {
        NormalizedPoint(x: x + width / 2.0, y: y + height / 2.0)
    }

    public static let full = NormalizedRect(x: 0, y: 0, width: scale, height: scale)
}

/// Codable geometry wrapper so core types remain independent of AppKit.
public struct ScreenRect: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ cgRect: CGRect) {
        self.x = Double(cgRect.origin.x)
        self.y = Double(cgRect.origin.y)
        self.width = Double(cgRect.size.width)
        self.height = Double(cgRect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Describes a macOS display or captured window in global top-left `CGEvent` coordinates.
public struct DisplayGeometry: Codable, Sendable, Equatable, Hashable {
    public var displayID: UInt32
    /// Bounds in global macOS Quartz/CGEvent point space (origin at top-left of main display).
    public var globalFrame: ScreenRect
    /// Backing scale factor (e.g. `2.0` on Retina displays).
    public var scaleFactor: Double

    public init(displayID: UInt32, globalFrame: ScreenRect, scaleFactor: Double = 2.0) {
        self.displayID = displayID
        self.globalFrame = globalFrame
        self.scaleFactor = max(scaleFactor, 1.0)
    }

    public var pixelWidth: Int {
        Int((globalFrame.width * scaleFactor).rounded())
    }

    public var pixelHeight: Int {
        Int((globalFrame.height * scaleFactor).rounded())
    }
}

/// Converts between `[0, 1000]` normalized model coordinates, global `CGEvent`/`AXUIElement`
/// coordinates (top-left origin), and local SwiftUI overlay coordinates.
public enum CoordinateMapper {
    public static func normalizedToGlobalCGPoint(
        _ point: NormalizedPoint,
        in geometry: DisplayGeometry
    ) -> CGPoint {
        let gx = geometry.globalFrame.x + (point.x / NormalizedPoint.scale) * geometry.globalFrame.width
        let gy = geometry.globalFrame.y + (point.y / NormalizedPoint.scale) * geometry.globalFrame.height
        return CGPoint(x: gx, y: gy)
    }

    public static func globalCGPointToNormalized(
        _ point: CGPoint,
        in geometry: DisplayGeometry
    ) -> NormalizedPoint {
        guard geometry.globalFrame.width > 0, geometry.globalFrame.height > 0 else {
            return NormalizedPoint(x: 0, y: 0)
        }
        let nx = ((Double(point.x) - geometry.globalFrame.x) / geometry.globalFrame.width) * NormalizedPoint.scale
        let ny = ((Double(point.y) - geometry.globalFrame.y) / geometry.globalFrame.height) * NormalizedPoint.scale
        return NormalizedPoint(x: nx, y: ny)
    }

    public static func normalizedRectToGlobalCGRect(
        _ rect: NormalizedRect,
        in geometry: DisplayGeometry
    ) -> CGRect {
        let gx = geometry.globalFrame.x + (rect.x / NormalizedRect.scale) * geometry.globalFrame.width
        let gy = geometry.globalFrame.y + (rect.y / NormalizedRect.scale) * geometry.globalFrame.height
        let gw = (rect.width / NormalizedRect.scale) * geometry.globalFrame.width
        let gh = (rect.height / NormalizedRect.scale) * geometry.globalFrame.height
        return CGRect(x: gx, y: gy, width: gw, height: gh)
    }

    public static func globalCGRectToNormalized(
        _ rect: CGRect,
        in geometry: DisplayGeometry
    ) -> NormalizedRect {
        guard geometry.globalFrame.width > 0, geometry.globalFrame.height > 0 else {
            return NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        }
        let nx = ((Double(rect.origin.x) - geometry.globalFrame.x) / geometry.globalFrame.width) * NormalizedRect.scale
        let ny = ((Double(rect.origin.y) - geometry.globalFrame.y) / geometry.globalFrame.height) * NormalizedRect.scale
        let nw = (Double(rect.size.width) / geometry.globalFrame.width) * NormalizedRect.scale
        let nh = (Double(rect.size.height) / geometry.globalFrame.height) * NormalizedRect.scale
        return NormalizedRect(x: nx, y: ny, width: nw, height: nh)
    }

    /// Maps normalized coordinates into a local top-left-origin SwiftUI view covering `geometry`.
    public static func normalizedRectToLocalViewRect(
        _ rect: NormalizedRect,
        viewSize: CGSize
    ) -> CGRect {
        let vx = (rect.x / NormalizedRect.scale) * Double(viewSize.width)
        let vy = (rect.y / NormalizedRect.scale) * Double(viewSize.height)
        let vw = (rect.width / NormalizedRect.scale) * Double(viewSize.width)
        let vh = (rect.height / NormalizedRect.scale) * Double(viewSize.height)
        return CGRect(x: vx, y: vy, width: vw, height: vh)
    }

    public static func normalizedPointToLocalViewPoint(
        _ point: NormalizedPoint,
        viewSize: CGSize
    ) -> CGPoint {
        let vx = (point.x / NormalizedPoint.scale) * Double(viewSize.width)
        let vy = (point.y / NormalizedPoint.scale) * Double(viewSize.height)
        return CGPoint(x: vx, y: vy)
    }

    /// Converts a macOS Quartz global top-left-origin `CGRect` (used by `CGDisplayBounds`,
    /// `ScreenCaptureKit`, `CGEvent`, and `AXUIElement`) into an AppKit bottom-left-origin
    /// `CGRect` suitable for positioning an `NSPanel` / `NSWindow` on any display.
    public static func globalQuartzRectToAppKitRect(
        _ quartzRect: CGRect,
        primaryDisplayHeight: Double
    ) -> CGRect {
        let appKitY = primaryDisplayHeight - (Double(quartzRect.origin.y) + Double(quartzRect.size.height))
        return CGRect(
            x: Double(quartzRect.origin.x),
            y: appKitY,
            width: Double(quartzRect.size.width),
            height: Double(quartzRect.size.height)
        )
    }
}
