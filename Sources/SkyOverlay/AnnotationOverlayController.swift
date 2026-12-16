import AppKit
import Combine
import SkyCore
import SwiftUI

@MainActor
public final class AnnotationOverlayStore: ObservableObject {
    @Published public private(set) var items: [AnnotationItem] = []
    private var expiryTasks: [String: Task<Void, Never>] = [:]

    public init() {}

    public func add(_ item: AnnotationItem) {
        expiryTasks[item.id]?.cancel()
        items.removeAll { $0.id == item.id }
        items.append(item)

        if let ttl = item.ttlSeconds, ttl > 0 {
            let itemID = item.id
            expiryTasks[itemID] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(ttl * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.remove(id: itemID)
            }
        }
    }

    public func remove(id: String) {
        expiryTasks[id]?.cancel()
        expiryTasks.removeValue(forKey: id)
        items.removeAll { $0.id == id }
    }

    public func clearAll() {
        for task in expiryTasks.values {
            task.cancel()
        }
        expiryTasks.removeAll()
        items.removeAll()
    }
}

/// Manages a click-through transparent full-screen `NSPanel` excluded from screen capture
/// (`sharingType = .none`) to draw highlights, arrows, labels, and click ripples.
@MainActor
public final class AnnotationOverlayController {
    public let store = AnnotationOverlayStore()
    private var panel: NSPanel?

    public init() {}

    public func attach(to screen: NSScreen? = NSScreen.main) {
        guard let targetScreen = screen ?? NSScreen.screens.first else { return }
        attach(toAppKitFrame: targetScreen.frame)
    }

    /// Dynamically positions the single click-through transparent overlay to align 1:1 with the
    /// currently captured display or window (`DisplayGeometry` in Quartz global top-left space).
    public func attach(to geometry: DisplayGeometry) {
        let primaryHeight = Double(CGDisplayBounds(CGMainDisplayID()).height)
        let appKitFrame = CoordinateMapper.globalQuartzRectToAppKitRect(
            geometry.globalFrame.cgRect,
            primaryDisplayHeight: primaryHeight
        )
        attach(toAppKitFrame: appKitFrame)
    }

    private func attach(toAppKitFrame frame: NSRect) {
        if let existing = panel {
            if existing.frame != frame {
                existing.setFrame(frame, display: true)
            }
            existing.orderFrontRegardless()
            return
        }

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.sharingType = .none
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        panel.contentView = NSHostingView(rootView: AnnotationCanvasView(store: store))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    public func show(_ item: AnnotationItem) {
        if panel == nil {
            attach()
        }
        store.add(item)
    }

    public func clearAll() {
        store.clearAll()
    }

    public func detach() {
        store.clearAll()
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct AnnotationCanvasView: View {
    @ObservedObject var store: AnnotationOverlayStore

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                ForEach(store.items) { item in
                    AnnotationItemView(item: item, canvasSize: proxy.size)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct AnnotationItemView: View {
    let item: AnnotationItem
    let canvasSize: CGSize
    @State private var pulse = false

    private var accentColor: Color {
        Color(hex: item.colorHex) ?? Color(red: 0.22, green: 0.74, blue: 0.97)
    }

    var body: some View {
        let localRect = CoordinateMapper.normalizedRectToLocalViewRect(item.rect, viewSize: canvasSize)

        ZStack(alignment: .topLeading) {
            switch item.style {
            case .highlight:
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accentColor.opacity(pulse ? 0.16 : 0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(accentColor, lineWidth: 3)
                            .shadow(color: accentColor.opacity(0.65), radius: 8)
                    )
                    .frame(width: max(localRect.width, 24), height: max(localRect.height, 24))
                    .position(x: localRect.midX, y: localRect.midY)

                if let label = item.label, !label.isEmpty {
                    calloutBadge(text: label, color: accentColor)
                        .position(
                            x: clamp(localRect.midX, min: 90, max: max(90, canvasSize.width - 90)),
                            y: max(26, localRect.minY - 22)
                        )
                }

            case .arrow(let origin):
                let fromPoint = CoordinateMapper.normalizedPointToLocalViewPoint(origin, viewSize: canvasSize)
                let toPoint = CGPoint(x: localRect.midX, y: localRect.midY)

                ArrowShape(from: fromPoint, to: toPoint)
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: accentColor.opacity(0.7), radius: 6)

                Circle()
                    .stroke(accentColor, lineWidth: 3)
                    .frame(width: pulse ? 34 : 24, height: pulse ? 34 : 24)
                    .position(toPoint)

                if let label = item.label, !label.isEmpty {
                    calloutBadge(text: label, color: accentColor)
                        .position(
                            x: clamp(fromPoint.x, min: 90, max: max(90, canvasSize.width - 90)),
                            y: max(26, fromPoint.y - 20)
                        )
                }

            case .label:
                calloutBadge(text: item.label ?? "Guide", color: accentColor)
                    .position(x: localRect.midX, y: localRect.midY)

            case .ripple:
                ZStack {
                    Circle()
                        .stroke(accentColor.opacity(pulse ? 0.15 : 0.9), lineWidth: 3)
                        .frame(width: pulse ? 64 : 18, height: pulse ? 64 : 18)
                    Circle()
                        .fill(accentColor)
                        .frame(width: 10, height: 10)
                }
                .position(x: localRect.midX, y: localRect.midY)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private func calloutBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.82))
                    .overlay(Capsule().stroke(color, lineWidth: 1.5))
            )
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }

    private func clamp(_ value: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, low), high)
    }
}

private struct ArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)

        let angle = atan2(to.y - from.y, to.x - from.x)
        let headLength: CGFloat = 14
        let spread: CGFloat = .pi / 6

        let wing1 = CGPoint(
            x: to.x - headLength * cos(angle - spread),
            y: to.y - headLength * sin(angle - spread)
        )
        let wing2 = CGPoint(
            x: to.x - headLength * cos(angle + spread),
            y: to.y - headLength * sin(angle + spread)
        )
        path.move(to: to)
        path.addLine(to: wing1)
        path.move(to: to)
        path.addLine(to: wing2)
        return path
    }
}

private extension Color {
    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let rgb = UInt64(cleaned, radix: 16) else { return nil }
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}
