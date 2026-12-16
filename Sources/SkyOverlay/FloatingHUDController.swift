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

/// Non-activating floating capsule HUD (`sharingType = .none`) anchored near the top-center
/// of the main screen so users always see live voice status, mode, and confirmation controls.
@MainActor
public final class FloatingHUDController {
    public let viewModel: FloatingHUDViewModel
    private var panel: NSPanel?

    public init(viewModel: FloatingHUDViewModel = FloatingHUDViewModel()) {
        self.viewModel = viewModel
    }

    public func show(on screen: NSScreen? = NSScreen.main) {
        let targetScreen = screen ?? NSScreen.screens.first
        let width: CGFloat = 460
        let height: CGFloat = 68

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
}

private struct FloatingHUDView: View {
    @ObservedObject var viewModel: FloatingHUDViewModel

    private var statusColor: Color {
        switch viewModel.sessionState {
        case .idle: return .gray
        case .connecting, .reconnecting: return .yellow
        case .listening: return .cyan
        case .speaking: return .green
        case .executingFastAction, .runningWorkerTask: return .orange
        case .awaitingConfirmation: return .yellow
        case .pausedByTakeover, .emergencyStopped: return .red
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                    .shadow(color: statusColor.opacity(0.8), radius: 4)

                Button {
                    viewModel.onToggleMode?()
                } label: {
                    let lang = viewModel.language
                    let label = viewModel.operatingMode == .guide
                        ? L10n.text(.modeGuide, language: lang)
                        : (viewModel.dryRun ? L10n.text(.modeActDry, language: lang) : L10n.text(.modeAct, language: lang))
                    Text(label)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                viewModel.operatingMode == .guide
                                    ? Color.blue.opacity(0.35)
                                    : Color.orange.opacity(0.35)
                            )
                        )
                }
                .buttonStyle(.plain)

                Text(viewModel.subtitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if viewModel.pendingConfirmation != nil {
                    Button(L10n.text(.hudConfirmButton, language: viewModel.language)) {
                        viewModel.onApproveConfirmation?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(L10n.text(.hudCancelButton, language: viewModel.language)) {
                        viewModel.onDenyConfirmation?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button {
                        viewModel.onToggleSession?()
                    } label: {
                        Image(systemName: viewModel.sessionState == .idle ? "mic.fill" : "stop.circle.fill")
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text(.hudTooltipToggleLive, language: viewModel.language))

                    Button {
                        viewModel.onEmergencyStop?()
                    } label: {
                        Image(systemName: "hand.raised.fill")
                            .foregroundStyle(.red.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text(.hudTooltipEmergencyStop, language: viewModel.language))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.84))
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(statusColor.opacity(0.55), lineWidth: 1.2)
                    )
            )
        }
        .padding(6)
    }
}
