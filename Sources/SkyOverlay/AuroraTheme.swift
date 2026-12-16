import AppKit
import SkyCore
import SwiftUI

/// Centralized Design Tokens for SkyHarness.
/// Designed around Plan A (Aurora Glass) while remaining extensible to additional themes.
public struct SkyThemeTokens: Sendable {
    // MARK: - Surface & Glass Colors
    public let canvasTint: Color
    public let cardBackground: Color
    public let cardHoverBackground: Color
    public let cardElevatedBackground: Color
    public let hudBackdropTint: Color
    public let inputBackground: Color

    // MARK: - Borders & Specular Highlights
    public let topHighlightStart: Color
    public let topHighlightEnd: Color
    public let borderSubtle: Color
    public let borderStrong: Color

    // MARK: - Semantic & Aurora Accent Colors
    public let auroraIce: Color
    public let auroraViolet: Color
    public let auroraCyan: Color
    public let stateStandby: Color
    public let stateListening: Color
    public let stateThinking: Color
    public let stateExecuting: Color
    public let stateSuccess: Color
    public let stateDanger: Color

    // MARK: - Typography Colors
    public let textPrimary: Color
    public let textSecondary: Color
    public let textMuted: Color

    // MARK: - Radii
    public let radiusWindow: CGFloat
    public let radiusCard: CGFloat
    public let radiusControl: CGFloat
    public let radiusKbd: CGFloat

    // MARK: - Spacing Scale (4pt base)
    public let spaceXS: CGFloat
    public let spaceSM: CGFloat
    public let spaceMD: CGFloat
    public let spaceLG: CGFloat
    public let spaceXL: CGFloat

    // MARK: - Motion Durations
    public let motionFast: Double
    public let motionStandard: Double
    public let motionBreath: Double

    public static let auroraGlass = SkyThemeTokens(
        canvasTint: Color(red: 0.043, green: 0.059, blue: 0.102).opacity(0.86),        // #0B0F1A
        cardBackground: Color.white.opacity(0.048),
        cardHoverBackground: Color.white.opacity(0.082),
        cardElevatedBackground: Color(red: 0.082, green: 0.106, blue: 0.173).opacity(0.78),
        hudBackdropTint: Color(red: 0.043, green: 0.059, blue: 0.102).opacity(0.76),
        inputBackground: Color.black.opacity(0.28),
        topHighlightStart: Color.white.opacity(0.24),
        topHighlightEnd: Color.white.opacity(0.04),
        borderSubtle: Color.white.opacity(0.09),
        borderStrong: Color.white.opacity(0.18),
        auroraIce: Color(red: 0.220, green: 0.741, blue: 0.973),       // #38BDF8
        auroraViolet: Color(red: 0.506, green: 0.549, blue: 0.973),    // #818CF8
        auroraCyan: Color(red: 0.133, green: 0.827, blue: 0.933),      // #22D3EE
        stateStandby: Color(red: 0.392, green: 0.455, blue: 0.545),    // #64748B
        stateListening: Color(red: 0.220, green: 0.741, blue: 0.973),  // #38BDF8
        stateThinking: Color(red: 0.655, green: 0.545, blue: 0.980),   // #A78BFA
        stateExecuting: Color(red: 0.961, green: 0.620, blue: 0.043),  // #F59E0B
        stateSuccess: Color(red: 0.204, green: 0.827, blue: 0.600),    // #34D399
        stateDanger: Color(red: 0.957, green: 0.247, blue: 0.369),     // #F43F5E
        textPrimary: Color(red: 0.973, green: 0.980, blue: 0.988),     // #F8FAFC
        textSecondary: Color(red: 0.580, green: 0.639, blue: 0.722),   // #94A3B8
        textMuted: Color(red: 0.392, green: 0.455, blue: 0.545),       // #64748B
        radiusWindow: 16,
        radiusCard: 14,
        radiusControl: 10,
        radiusKbd: 6,
        spaceXS: 4,
        spaceSM: 8,
        spaceMD: 12,
        spaceLG: 16,
        spaceXL: 20,
        motionFast: 0.18,
        motionStandard: 0.24,
        motionBreath: 1.35
    )

    public var auroraGradient: LinearGradient {
        LinearGradient(
            colors: [auroraIce, auroraViolet, auroraCyan],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    public var topSpecularStroke: LinearGradient {
        LinearGradient(
            colors: [topHighlightStart, topHighlightEnd, Color.white.opacity(0.02)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public func color(for phase: VoiceVisualPhase) -> Color {
        switch phase {
        case .standby: return stateStandby
        case .listening: return stateListening
        case .thinking: return stateThinking
        case .executing: return stateExecuting
        }
    }
}

/// Native macOS `NSVisualEffectView` frosted glass backdrop.
public struct AuroraVisualEffectView: NSViewRepresentable {
    public var material: NSVisualEffectView.Material
    public var blendingMode: NSVisualEffectView.BlendingMode

    public init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Reusable frosted glass card with subtle 1px top specular highlight and optional hover glow.
public struct AuroraCard<Content: View>: View {
    private let theme: SkyThemeTokens
    private let padding: CGFloat
    private let interactive: Bool
    private let content: () -> Content
    @State private var isHovered = false

    public init(
        theme: SkyThemeTokens = .auroraGlass,
        padding: CGFloat = 14,
        interactive: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.theme = theme
        self.padding = padding
        self.interactive = interactive
        self.content = content
    }

    public var body: some View {
        content()
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                    .fill(isHovered && interactive ? theme.cardHoverBackground : theme.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                    .stroke(theme.topSpecularStroke, lineWidth: 1)
            )
            .onHover { hovering in
                guard interactive else { return }
                withAnimation(.easeOut(duration: theme.motionFast)) {
                    isHovered = hovering
                }
            }
    }
}

/// Crisp Raycast/Linear-style monospace keyboard shortcut cap (`⌃Space`, `Esc×2`, `⌥`).
public struct KbdBadge: View {
    public let keys: String
    private let onBrightSurface: Bool
    private let theme: SkyThemeTokens

    public init(_ keys: String, onBrightSurface: Bool = false, theme: SkyThemeTokens = .auroraGlass) {
        self.keys = keys
        self.onBrightSurface = onBrightSurface
        self.theme = theme
    }

    public var body: some View {
        Text(keys)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(onBrightSurface ? Color.black.opacity(0.86) : theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: theme.radiusKbd, style: .continuous)
                    .fill(onBrightSurface ? Color.black.opacity(0.14) : Color.white.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: theme.radiusKbd, style: .continuous)
                            .stroke(
                                onBrightSurface ? AnyShapeStyle(Color.black.opacity(0.22)) : AnyShapeStyle(theme.topSpecularStroke),
                                lineWidth: 0.8
                            )
                    )
            )
    }
}

/// Interactive Aurora pill button with tactile hover & press transitions.
public struct AuroraPillButtonStyle: ButtonStyle {
    public enum Tone {
        case neutral
        case aurora
        case danger
        case subtle
    }

    private let tone: Tone
    private let theme: SkyThemeTokens

    public init(tone: Tone = .neutral, theme: SkyThemeTokens = .auroraGlass) {
        self.tone = tone
        self.theme = theme
    }

    public func makeBody(configuration: Configuration) -> some View {
        PillButtonContainer(configuration: configuration, tone: tone, theme: theme)
    }

    private struct PillButtonContainer: View {
        let configuration: Configuration
        let tone: Tone
        let theme: SkyThemeTokens
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(backgroundShape)
                .overlay(
                    RoundedRectangle(cornerRadius: theme.radiusControl, style: .continuous)
                        .stroke(borderColor, lineWidth: 1)
                )
                .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
                .animation(.easeOut(duration: theme.motionFast), value: configuration.isPressed)
                .animation(.easeOut(duration: theme.motionFast), value: isHovered)
                .onHover { isHovered = $0 }
        }

        private var foregroundColor: Color {
            switch tone {
            case .aurora: return Color.black.opacity(0.92)
            case .danger: return Color.white
            case .neutral, .subtle: return theme.textPrimary
            }
        }

        @ViewBuilder
        private var backgroundShape: some View {
            let rect = RoundedRectangle(cornerRadius: theme.radiusControl, style: .continuous)
            switch tone {
            case .aurora:
                rect.fill(
                    LinearGradient(
                        colors: isHovered
                            ? [theme.auroraCyan, theme.auroraIce]
                            : [theme.auroraIce, theme.auroraViolet],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            case .danger:
                rect.fill(theme.stateDanger.opacity(isHovered ? 0.96 : 0.82))
            case .neutral:
                rect.fill(Color.white.opacity(isHovered ? 0.13 : 0.08))
            case .subtle:
                rect.fill(Color.white.opacity(isHovered ? 0.09 : 0.04))
            }
        }

        private var borderColor: Color {
            switch tone {
            case .aurora: return Color.white.opacity(0.28)
            case .danger: return theme.stateDanger.opacity(0.55)
            case .neutral, .subtle: return isHovered ? theme.borderStrong : theme.borderSubtle
            }
        }
    }
}

/// Four-phase Aurora voice visualizer:
/// - `.standby`: static subtle bars with ZERO running animation / ZERO CPU wakeups
/// - `.listening`: 5 real-time audio-level driven ice-blue/violet-cyan waveform bars
/// - `.thinking`: smooth Aurora breathing wave
/// - `.executing`: warm amber-gold animated activity bars
public struct AuroraVoiceWaveform: View {
    public let phase: VoiceVisualPhase
    public let audioLevel: Double
    private let theme: SkyThemeTokens
    private let compact: Bool

    @State private var breathPhase = false

    public init(
        phase: VoiceVisualPhase,
        audioLevel: Double,
        compact: Bool = false,
        theme: SkyThemeTokens = .auroraGlass
    ) {
        self.phase = phase
        self.audioLevel = min(max(audioLevel, 0.0), 1.0)
        self.compact = compact
        self.theme = theme
    }

    private var barWeights: [Double] {
        [0.52, 0.84, 1.0, 0.82, 0.56]
    }

    public var body: some View {
        let maxH: CGFloat = compact ? 18 : 24
        let minH: CGFloat = compact ? 4 : 5
        let barW: CGFloat = compact ? 3 : 3.5

        HStack(spacing: compact ? 2.5 : 3) {
            ForEach(0..<5, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barFill)
                    .frame(width: barW, height: barHeight(index: index, minH: minH, maxH: maxH))
                    .shadow(color: glowColor.opacity(phase == .standby ? 0 : 0.55), radius: 4)
            }
        }
        .frame(height: maxH)
        .animation(.easeOut(duration: 0.14), value: audioLevel)
        .animation(.easeOut(duration: theme.motionStandard), value: phase)
        .onChange(of: phase) { _, newPhase in
            updateBreathAnimation(for: newPhase)
        }
        .onAppear {
            updateBreathAnimation(for: phase)
        }
    }

    private func updateBreathAnimation(for currentPhase: VoiceVisualPhase) {
        if currentPhase == .thinking || currentPhase == .executing {
            breathPhase = false
            withAnimation(.easeInOut(duration: theme.motionBreath).repeatForever(autoreverses: true)) {
                breathPhase = true
            }
        } else {
            // Standby & Listening keep zero continuous background animation timers!
            withAnimation(.easeOut(duration: theme.motionFast)) {
                breathPhase = false
            }
        }
    }

    private func barHeight(index: Int, minH: CGFloat, maxH: CGFloat) -> CGFloat {
        switch phase {
        case .standby:
            return minH + (index == 2 ? 2 : 0)
        case .listening:
            let weight = barWeights[index]
            let floorBoost = 0.18 + audioLevel * 0.82
            return minH + CGFloat(floorBoost * weight) * (maxH - minH)
        case .thinking:
            let base = index.isMultiple(of: 2) ? (breathPhase ? 0.72 : 0.30) : (breathPhase ? 0.36 : 0.78)
            return minH + CGFloat(base) * (maxH - minH)
        case .executing:
            let offset = Double(index) * 0.16
            let v = breathPhase ? (0.35 + offset) : (0.85 - offset * 0.7)
            return minH + CGFloat(min(max(v, 0.2), 1.0)) * (maxH - minH)
        }
    }

    private var barFill: LinearGradient {
        switch phase {
        case .standby:
            return LinearGradient(colors: [theme.stateStandby, theme.stateStandby.opacity(0.65)], startPoint: .top, endPoint: .bottom)
        case .listening:
            return LinearGradient(colors: [theme.auroraCyan, theme.auroraIce, theme.auroraViolet], startPoint: .top, endPoint: .bottom)
        case .thinking:
            return LinearGradient(colors: [theme.auroraViolet, theme.auroraIce], startPoint: .top, endPoint: .bottom)
        case .executing:
            return LinearGradient(colors: [theme.stateExecuting, Color.orange], startPoint: .top, endPoint: .bottom)
        }
    }

    private var glowColor: Color {
        theme.color(for: phase)
    }
}
