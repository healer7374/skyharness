import AppKit
import Combine
import SkyCore
import SwiftUI

@MainActor
public final class AnnotationOverlayStore: ObservableObject {
    @Published public private(set) var items: [AnnotationItem] = []
    private var expiryTasks: [String: Task<Void, Never>] = [:]
    private var nextSequenceNumber: Int = 1

    public init() {}

    public func add(_ item: AnnotationItem) {
        expiryTasks[item.id]?.cancel()
        items.removeAll { $0.id == item.id }

        var numbered = item
        if numbered.badgeNumber == nil, numbered.style != .ripple {
            numbered.badgeNumber = nextSequenceNumber
            nextSequenceNumber += 1
        }
        items.append(numbered)

        if let ttl = numbered.ttlSeconds, ttl > 0 {
            let itemID = numbered.id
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
        if items.isEmpty {
            nextSequenceNumber = 1
        }
    }

    public func clearAll() {
        for task in expiryTasks.values {
            task.cancel()
        }
        expiryTasks.removeAll()
        items.removeAll()
        nextSequenceNumber = 1
    }
}

/// Manages a click-through transparent full-screen `NSPanel` excluded from screen capture
/// (`sharingType = .none`) rendering high-contrast Aurora focus boxes, floating monospace
/// numeric badges (`01`, `02`), smooth guide arrows, and click ripples readable on both light
/// and dark wallpapers.
@MainActor
public final class AnnotationOverlayController {
    public let store = AnnotationOverlayStore()
    private var panel: NSPanel?

    public init() {}

    public func attach(to screen: NSScreen? = NSScreen.main) {
        guard let targetScreen = screen ?? NSScreen.screens.first else { return }
        attach(toAppKitFrame: targetScreen.frame)
    }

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
    @State private var appeared = false
    @State private var softPulse = false

    private let theme = SkyThemeTokens.auroraGlass

    private var accentColor: Color {
        Color(hex: item.colorHex) ?? theme.auroraIce
    }

    private var badgeText: String? {
        item.badgeNumber.map { String(format: "%02d", $0) }
    }

    var body: some View {
        let localRect = CoordinateMapper.normalizedRectToLocalViewRect(item.rect, viewSize: canvasSize)
        let boxW = max(localRect.width, 30)
        let boxH = max(localRect.height, 30)

        ZStack(alignment: .topLeading) {
            switch item.style {
            case .highlight:
                // Dual-contrast soft-glow focus frame: outer dark halo ensures legibility on white
                // wallpapers; inner Aurora gradient stroke + soft outer bloom pops on dark screens.
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(accentColor.opacity(softPulse ? 0.13 : 0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.black.opacity(0.68), lineWidth: 5.0)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [accentColor, theme.auroraViolet, accentColor],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 2.2
                            )
                            .shadow(color: accentColor.opacity(softPulse ? 0.8 : 0.45), radius: softPulse ? 14 : 8)
                    )
                    .frame(width: boxW, height: boxH)
                    .position(x: localRect.midX, y: localRect.midY)

                // Floating rounded monospace numeric badge + callout pill anchored cleanly above top-left
                floatingTag(number: badgeText, text: item.label, accent: accentColor)
                    .position(
                        x: clamp(localRect.minX + 68, min: 76, max: max(76, canvasSize.width - 96)),
                        y: max(26, localRect.minY - 22)
                    )

            case .arrow(let origin):
                let fromPoint = CoordinateMapper.normalizedPointToLocalViewPoint(origin, viewSize: canvasSize)
                let toPoint = CGPoint(x: localRect.midX, y: localRect.midY)

                // Dark contrast backing + glowing Aurora foreground arrow
                ArrowShape(from: fromPoint, to: toPoint)
                    .stroke(Color.black.opacity(0.62), style: StrokeStyle(lineWidth: 6.0, lineCap: .round, lineJoin: .round))
                ArrowShape(from: fromPoint, to: toPoint)
                    .stroke(
                        LinearGradient(colors: [theme.auroraViolet, accentColor], startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: accentColor.opacity(0.75), radius: 8)

                // Dual-contrast target reticle
                ZStack {
                    Circle()
                        .stroke(Color.black.opacity(0.65), lineWidth: 5.0)
                        .frame(width: softPulse ? 34 : 26, height: softPulse ? 34 : 26)
                    Circle()
                        .stroke(accentColor, lineWidth: 2.4)
                        .frame(width: softPulse ? 34 : 26, height: softPulse ? 34 : 26)
                        .shadow(color: accentColor.opacity(0.8), radius: 8)
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6, height: 6)
                }
                .position(toPoint)

                if badgeText != nil || (item.label?.isEmpty == false) {
                    floatingTag(number: badgeText, text: item.label, accent: accentColor)
                        .position(
                            x: clamp(fromPoint.x, min: 84, max: max(84, canvasSize.width - 84)),
                            y: max(26, fromPoint.y - 22)
                        )
                }

            case .label:
                floatingTag(number: badgeText, text: item.label ?? "Guide", accent: accentColor)
                    .position(x: localRect.midX, y: localRect.midY)

            case .ripple:
                ZStack {
                    Circle()
                        .stroke(Color.black.opacity(0.45), lineWidth: 4.5)
                        .frame(width: softPulse ? 56 : 18, height: softPulse ? 56 : 18)
                    Circle()
                        .stroke(accentColor.opacity(softPulse ? 0.20 : 0.95), lineWidth: 2.6)
                        .frame(width: softPulse ? 56 : 18, height: softPulse ? 56 : 18)
                        .shadow(color: accentColor.opacity(0.75), radius: 8)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(accentColor, lineWidth: 2))
                }
                .position(x: localRect.midX, y: localRect.midY)
            }
        }
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : 0.96)
        .onAppear {
            withAnimation(.easeOut(duration: theme.motionStandard)) {
                appeared = true
            }
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                softPulse = true
            }
        }
    }

    /// High-contrast floating rounded monospace numeric badge + label pill readable on any wallpaper.
    private func floatingTag(number: String?, text: String?, accent: Color) -> some View {
        HStack(spacing: 6) {
            if let number {
                Text(number)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.04, green: 0.06, blue: 0.10))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(accent)
                    )
            }
            if let text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [accent.opacity(0.9), Color.white.opacity(0.22)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.2
                        )
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 10, y: 3)
        .shadow(color: accent.opacity(0.32), radius: 8)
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
