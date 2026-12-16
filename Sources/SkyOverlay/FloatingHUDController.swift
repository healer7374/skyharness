import AppKit
import Combine
import SkyCore
import SwiftUI

public struct PendingConfirmationPrompt: Sendable, Equatable, Identifiable {
    public var id: String
    public var summary: String
    public var reason: String
    public var category: HighRiskCategory

    public init(
        id: String = UUID().uuidString,
        summary: String,
        reason: String,
        category: HighRiskCategory
    ) {
        self.id = id
        self.summary = summary
        self.reason = reason
        self.category = category
    }
}

@MainActor
public final class FloatingHUDViewModel: ObservableObject {
    @Published public var sessionState: LiveSessionState = .idle
    @Published public var operatingMode: OperatingMode = .guide
    @Published public var dryRun: Bool = false
    @Published public var audioLevel: Double = 0.0
    @Published public var language: ResolvedLanguage = AppLanguage.system.resolved()
    @Published public var subtitle: String = L10n.text(.hudReady, language: AppLanguage.system.resolved())
    @Published public var pendingConfirmation: PendingConfirmationPrompt?

    public var onToggleSession: (@MainActor () -> Void)?
    public var onToggleMode: (@MainActor () -> Void)?
    public var onEmergencyStop: (@MainActor () -> Void)?
    public var onApproveConfirmation: (@MainActor () -> Void)?
    public var onDenyConfirmation: (@MainActor () -> Void)?

    public init() {}
}

/// Dynamic Island-style Aurora Glass Floating Capsule HUD (`sharingType = .none`).
/// Smoothly adapts across Standby / Listening (live volume waveform) / Thinking / Executing
/// and slides open an inline confirmation shelf below the capsule on high-risk actions.
@MainActor
public final class FloatingHUDController {
    public let viewModel: FloatingHUDViewModel
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    public init(viewModel: FloatingHUDViewModel = FloatingHUDViewModel()) {
        self.viewModel = viewModel
        viewModel.$pendingConfirmation
            .sink { [weak self] prompt in
                self?.resizePanel(expanded: prompt != nil)
            }
            .store(in: &cancellables)
    }

    public func show(on screen: NSScreen? = NSScreen.main) {
        let targetScreen = screen ?? NSScreen.screens.first
        let width: CGFloat = 540
        let height: CGFloat = viewModel.pendingConfirmation != nil ? 138 : 70

        let origin: CGPoint = if let visible = targetScreen?.visibleFrame {
            CGPoint(
                x: visible.midX - width / 2,
                y: visible.maxY - height - 14
            )
        } else {
            CGPoint(x: 400, y: 800)
        }

        if let panel {
            panel.orderFrontRegardless()
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.sharingType = .none
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: FloatingHUDView(viewModel: viewModel))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    public func hide() {
        panel?.orderOut(nil)
    }

    private func resizePanel(expanded: Bool) {
        guard let panel else { return }
        let newHeight: CGFloat = expanded ? 138 : 70
        let oldFrame = panel.frame
        let deltaY = newHeight - oldFrame.height
        let updated = NSRect(
            x: oldFrame.origin.x,
            y: oldFrame.origin.y - deltaY,
            width: oldFrame.width,
            height: newHeight
        )
        panel.setFrame(updated, display: true, animate: true)
    }
}

private struct FloatingHUDView: View {
    @ObservedObject var viewModel: FloatingHUDViewModel
    private let theme = SkyThemeTokens.auroraGlass

    private var phase: VoiceVisualPhase {
        viewModel.sessionState.visualPhase
    }

    private var phaseBadgeText: String {
        let lang = viewModel.language
        switch phase {
        case .standby: return L10n.text(.phaseStandby, language: lang)
        case .listening: return L10n.text(.phaseListening, language: lang)
        case .thinking: return L10n.text(.phaseThinking, language: lang)
        case .executing: return L10n.text(.phaseExecuting, language: lang)
        }
    }

    private var accentColor: Color {
        if viewModel.sessionState == .emergencyStopped || viewModel.sessionState == .pausedByTakeover {
            return theme.stateDanger
        }
        return theme.color(for: phase)
    }

    var body: some View {
        VStack(spacing: 8) {
            mainCapsule

            if let prompt = viewModel.pendingConfirmation {
                confirmationShelf(prompt: prompt)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .animation(.easeOut(duration: theme.motionStandard), value: viewModel.pendingConfirmation != nil)
        .animation(.easeOut(duration: theme.motionStandard), value: viewModel.sessionState)
    }

    private var mainCapsule: some View {
        HStack(spacing: 10) {
            AuroraVoiceWaveform(
                phase: phase,
                audioLevel: viewModel.audioLevel,
                compact: true,
                theme: theme
            )
            .frame(width: 26)

            // Phase + Mode interactive pill
            Button {
                viewModel.onToggleMode?()
            } label: {
                let lang = viewModel.language
                let modeLabel = viewModel.operatingMode == .guide
                    ? L10n.text(.modeGuide, language: lang)
                    : (viewModel.dryRun ? L10n.text(.modeActDry, language: lang) : L10n.text(.modeAct, language: lang))
                HStack(spacing: 5) {
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6, height: 6)
                    Text("\(phaseBadgeText) · \(modeLabel)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(accentColor.opacity(0.18))
                        .overlay(Capsule().stroke(accentColor.opacity(0.42), lineWidth: 0.9))
                )
            }
            .buttonStyle(.plain)

            Text(viewModel.subtitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if phase == .executing {
                Button {
                    viewModel.onEmergencyStop?()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(L10n.text(.hudStopAction, language: viewModel.language))
                            .font(.system(size: 11, weight: .semibold))
                        KbdBadge("Esc×2", theme: theme)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(theme.stateDanger.opacity(0.88))
                    )
                }
                .buttonStyle(.plain)
                .help(L10n.text(.hudTooltipEmergencyStop, language: viewModel.language))
            } else {
                Button {
                    viewModel.onToggleSession?()
                } label: {
                    Image(systemName: viewModel.sessionState == .idle ? "mic.fill" : "waveform.slash")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(viewModel.sessionState == .idle ? theme.auroraIce : theme.textPrimary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help(L10n.text(.hudTooltipToggleLive, language: viewModel.language))

                Button {
                    viewModel.onEmergencyStop?()
                } label: {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.stateDanger)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(theme.stateDanger.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help(L10n.text(.hudTooltipEmergencyStop, language: viewModel.language))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            ZStack {
                AuroraVisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                theme.hudBackdropTint
                LinearGradient(
                    colors: [accentColor.opacity(phase == .standby ? 0.04 : 0.14), Color.clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
            .clipShape(Capsule(style: .continuous))
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            accentColor.opacity(phase == .standby ? 0.25 : 0.65),
                            theme.topHighlightStart,
                            Color.white.opacity(0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: .black.opacity(0.46), radius: 18, y: 7)
    }

    private func confirmationShelf(prompt: PendingConfirmationPrompt) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 15))
                .foregroundStyle(theme.stateExecuting)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(L10n.text(.hudConfirmPrefix, language: viewModel.language)): \(prompt.summary)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Text(prompt.reason)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(L10n.text(.hudConfirmButton, language: viewModel.language)) {
                viewModel.onApproveConfirmation?()
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .aurora, theme: theme))

            Button(L10n.text(.hudCancelButton, language: viewModel.language)) {
                viewModel.onDenyConfirmation?()
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            ZStack {
                AuroraVisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                theme.hudBackdropTint
                theme.stateExecuting.opacity(0.09)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(theme.stateExecuting.opacity(0.55), lineWidth: 1.1)
        )
        .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
    }
}
