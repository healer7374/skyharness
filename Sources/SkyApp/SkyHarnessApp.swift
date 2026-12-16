import AppKit
import SkyCore
import SkyLive
import SkyOverlay
import SkyTrace
import SwiftUI

private enum AppSection: String, CaseIterable {
    case command
    case settings
    case traces
}

@main
struct SkyHarnessApp: App {
    @StateObject private var controller = SkyAppController()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        Window(controller.t(.windowTitle), id: "dashboard") {
            AuroraControlCenterView(controller: controller)
                .frame(minWidth: 840, minHeight: 620)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra("SkyHarness", systemImage: controller.isLiveSessionActive ? "waveform.circle.fill" : "waveform.circle") {
            Button(controller.isLiveSessionActive ? controller.t(.menuStopLive) : controller.t(.menuStartLive)) {
                controller.toggleLiveSession()
            }
            Button(controller.hudVisible ? controller.t(.hideHUD) : controller.t(.showHUD)) {
                controller.toggleHUD()
            }
            Button(controller.config.operatingMode == .guide ? controller.t(.menuSwitchToAct) : controller.t(.menuSwitchToGuide)) {
                controller.toggleOperatingMode()
            }
            Divider()
            Menu(controller.t(.labelInterfaceLanguage)) {
                ForEach(AppLanguage.allCases, id: \.self) { lang in
                    Button {
                        controller.setAppLanguage(lang)
                    } label: {
                        Text(controller.config.appLanguage == lang
                             ? "✓ \(controller.t(controller.languageKey(lang)))"
                             : controller.t(controller.languageKey(lang)))
                    }
                }
            }
            Divider()
            Button(controller.t(.menuTestOverlay)) { controller.runOverlayDemo() }
            Button(controller.t(.menuTestCapture)) { controller.runScreenCaptureDemo() }
            Button(controller.t(.menuTestAX)) { controller.runAXInspectionDemo() }
            Divider()
            Button(controller.t(.menuEmergencyStop)) {
                controller.triggerEmergencyStop(source: "Menu bar")
            }
            Button(controller.t(.menuQuit)) {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

// MARK: - Aurora Glass Main Window

private struct AuroraControlCenterView: View {
    @ObservedObject var controller: SkyAppController
    @State private var selectedSection: AppSection = .command
    private let theme = SkyThemeTokens.auroraGlass

    var body: some View {
        ZStack {
            // Native macOS frosted backdrop + deep Aurora glass tint + subtle ambient aurora light
            AuroraVisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()
            theme.canvasTint
                .ignoresSafeArea()
            RadialGradient(
                colors: [
                    theme.auroraIce.opacity(0.11),
                    theme.auroraViolet.opacity(0.06),
                    Color.clear,
                ],
                center: .top,
                startRadius: 20,
                endRadius: 520
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBrandAndNavBar
                Rectangle()
                    .fill(theme.borderSubtle)
                    .frame(height: 1)

                Group {
                    switch selectedSection {
                    case .command:
                        AuroraCommandView(controller: controller)
                    case .settings:
                        AuroraSettingsView(controller: controller)
                    case .traces:
                        AuroraTracesView(controller: controller)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.easeOut(duration: theme.motionFast), value: selectedSection)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(theme.topSpecularStroke, lineWidth: 1)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private var topBrandAndNavBar: some View {
        HStack(spacing: 14) {
            // Brand Mark + Live Phase Pill
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(theme.auroraGradient.opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(theme.auroraIce.opacity(0.45), lineWidth: 1)
                        )
                        .frame(width: 30, height: 30)
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(theme.auroraGradient)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("SkyHarness")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                    HStack(spacing: 5) {
                        let phase = controller.currentSessionState.visualPhase
                        Circle()
                            .fill(theme.color(for: phase))
                            .frame(width: 6, height: 6)
                        Text(phaseLabel(phase))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
            }
            .padding(.leading, 64) // Respect macOS traffic light buttons in hiddenTitleBar

            Spacer()

            // Floating Glass Segmented Navigation Capsule
            HStack(spacing: 3) {
                navPill(.command, title: controller.t(.navCommand), icon: "sparkles")
                navPill(.settings, title: controller.t(.navSettings), icon: "slider.horizontal.3")
                navPill(.traces, title: controller.t(.navTraces), icon: "clock.arrow.circlepath")
            }
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(Capsule().stroke(theme.borderSubtle, lineWidth: 1))
            )

            Spacer()

            // Language Hot-Switch Capsule + HUD Toggle + Primary Live CTA
            HStack(spacing: 8) {
                Menu {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Button {
                            controller.setAppLanguage(lang)
                        } label: {
                            Text(controller.config.appLanguage == lang
                                 ? "✓ \(controller.t(controller.languageKey(lang)))"
                                 : controller.t(controller.languageKey(lang)))
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 11))
                        Text(controller.t(controller.languageKey(controller.config.appLanguage)))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.06))
                            .overlay(Capsule().stroke(theme.borderSubtle, lineWidth: 0.9))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button {
                    controller.toggleHUD()
                } label: {
                    Image(systemName: controller.hudVisible ? "macwindow.on.rectangle" : "macwindow")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                .help(controller.t(.showHideHUD))

                Button {
                    controller.toggleLiveSession()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: controller.isLiveSessionActive ? "stop.fill" : "mic.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(controller.isLiveSessionActive ? controller.t(.stopLive) : controller.t(.startLive))
                        KbdBadge("⌃Space", onBrightSurface: !controller.isLiveSessionActive, theme: theme)
                    }
                }
                .buttonStyle(AuroraPillButtonStyle(tone: controller.isLiveSessionActive ? .danger : .aurora, theme: theme))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func navPill(_ section: AppSection, title: String, icon: String) -> some View {
        let selected = selectedSection == section
        return Button {
            withAnimation(.easeOut(duration: theme.motionFast)) {
                selectedSection = section
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? theme.textPrimary : theme.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(selected ? Color.white.opacity(0.12) : Color.clear)
                    .overlay(
                        Capsule().stroke(selected ? theme.topHighlightStart.opacity(0.6) : Color.clear, lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func phaseLabel(_ phase: VoiceVisualPhase) -> String {
        switch phase {
        case .standby: return controller.t(.phaseStandby)
        case .listening: return controller.t(.phaseListening)
        case .thinking: return controller.t(.phaseThinking)
        case .executing: return controller.t(.phaseExecuting)
        }
    }
}

// MARK: - Section 1: Command Console (Timeline + Inline Confirm/Error + Bottom Dock)

private struct AuroraCommandView: View {
    @ObservedObject var controller: SkyAppController
    @State private var manualGoal = ""
    @State private var permissionsExpanded = false
    private let theme = SkyThemeTokens.auroraGlass

    var body: some View {
        VStack(spacing: 12) {
            // Collapsible Permissions Banner (hidden once all 3 macOS permissions are granted)
            if !controller.allPermissionsGranted {
                permissionsBanner
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Inline Error Banner
            if let err = controller.activeErrorBanner {
                errorBanner(message: err)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Inline High-Risk Confirmation Strip
            if let prompt = controller.activeConfirmation {
                inlineConfirmationStrip(prompt: prompt)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Hero 4-State Aurora Voice Status Strip
            voiceHeroStrip

            // Centerpiece: Live Intent & Execution Timeline Card
            timelineCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom Command & Mode Control Dock
            bottomControlDock
        }
        .padding(16)
        .animation(.easeOut(duration: theme.motionStandard), value: controller.allPermissionsGranted)
        .animation(.easeOut(duration: theme.motionStandard), value: controller.activeConfirmation != nil)
        .animation(.easeOut(duration: theme.motionStandard), value: controller.activeErrorBanner != nil)
    }

    private var permissionsBanner: some View {
        AuroraCard(theme: theme, padding: 11) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .foregroundStyle(theme.stateExecuting)
                    Text(controller.t(.permissionsBannerTitle))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    Button(controller.t(.permRefresh)) {
                        controller.refreshPermissions()
                    }
                    .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))

                    Button(controller.t(.permissionsBannerFix)) {
                        withAnimation(.easeOut(duration: theme.motionFast)) {
                            permissionsExpanded.toggle()
                        }
                    }
                    .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
                }

                if permissionsExpanded {
                    Divider().overlay(theme.borderSubtle)
                    VStack(spacing: 7) {
                        permRow(controller.t(.permScreenRecording), granted: controller.screenRecordingGranted, action: controller.requestScreenRecordingPermission)
                        permRow(controller.t(.permAccessibility), granted: controller.accessibilityGranted, action: controller.requestAccessibilityPermission)
                        permRow(controller.t(.permMicrophone), granted: controller.microphoneGranted, action: controller.requestMicrophonePermission)
                    }
                }
            }
        }
    }

    private func permRow(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? theme.stateSuccess : theme.stateExecuting)
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            if granted {
                Text(controller.t(.permGranted))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.stateSuccess)
            } else {
                Button(controller.t(.permRequest), action: action)
                    .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
            }
        }
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(theme.stateDanger)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
            Spacer()
            Button(controller.t(.errorBannerDismiss)) {
                controller.dismissErrorBanner()
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                .fill(theme.stateDanger.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                        .stroke(theme.stateDanger.opacity(0.45), lineWidth: 1)
                )
        )
    }

    private func inlineConfirmationStrip(prompt: PendingConfirmationPrompt) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 17))
                .foregroundStyle(theme.stateExecuting)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(controller.t(.confirmBannerTitle)) · \(prompt.summary)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text(prompt.reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer()
            Button(controller.t(.hudConfirmButton)) {
                controller.resolveConfirmation(approved: true)
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .aurora, theme: theme))
            Button(controller.t(.hudCancelButton)) {
                controller.resolveConfirmation(approved: false)
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                .fill(theme.stateExecuting.opacity(0.13))
                .overlay(
                    RoundedRectangle(cornerRadius: theme.radiusCard, style: .continuous)
                        .stroke(theme.stateExecuting.opacity(0.55), lineWidth: 1)
                )
        )
    }

    private var voiceHeroStrip: some View {
        let phase = controller.currentSessionState.visualPhase
        return AuroraCard(theme: theme, padding: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.color(for: phase).opacity(phase == .standby ? 0.10 : 0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(theme.color(for: phase).opacity(0.35), lineWidth: 1)
                        )
                        .frame(width: 46, height: 38)
                    AuroraVoiceWaveform(
                        phase: phase,
                        audioLevel: controller.currentAudioLevel,
                        compact: false,
                        theme: theme
                    )
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(controller.currentSubtitle.isEmpty ? controller.t(.hudReady) : controller.currentSubtitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text("\(controller.config.liveProvider.model)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.auroraIce.opacity(0.85))
                        Text("·")
                            .foregroundStyle(theme.textMuted)
                        Text("\(controller.config.workerProvider.kind.displayName) / \(controller.config.workerProvider.model)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textSecondary)
                    }
                }

                Spacer()

                if controller.emergencyStopped || controller.humanTakeoverActive {
                    Button(controller.t(.diagClearStopLock)) {
                        controller.clearStopFlags()
                    }
                    .buttonStyle(AuroraPillButtonStyle(tone: .aurora, theme: theme))
                } else if phase == .executing || controller.isWorkerRunning {
                    Button {
                        controller.triggerEmergencyStop(source: "Command bar")
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                            Text(controller.t(.hudStopAction))
                            KbdBadge("Esc×2", theme: theme)
                        }
                    }
                    .buttonStyle(AuroraPillButtonStyle(tone: .danger, theme: theme))
                }
            }
        }
    }

    private var timelineCard: some View {
        AuroraCard(theme: theme, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(controller.t(.timelineHeader))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                    Spacer()
                    if !controller.timeline.isEmpty {
                        Button(controller.t(.timelineClear)) {
                            controller.clearTimeline()
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                        .buttonStyle(.plain)
                    }
                }

                if controller.timeline.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "sparkles")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(theme.auroraGradient)
                        Text(controller.t(.timelineEmptyTitle))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                        Text(controller.t(.timelineEmptySubtitle))
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                        HStack(spacing: 8) {
                            Button(controller.t(.diagOverlay)) { controller.runOverlayDemo() }
                                .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
                            Button(controller.t(.diagCapture)) { controller.runScreenCaptureDemo() }
                                .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                            Button(controller.t(.diagHighRisk)) { controller.runHighRiskGateDemo() }
                                .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                        }
                        .padding(.top, 4)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(controller.timeline) { entry in
                                timelineRow(entry)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                }
            }
        }
    }

    private func timelineRow(_ entry: TimelineEntry) -> some View {
        let (icon, color): (String, Color) = switch entry.kind {
        case .voice: ("waveform", theme.auroraIce)
        case .action: ("cursorarrow.click.2", theme.stateSuccess)
        case .annotation: ("viewfinder", theme.auroraCyan)
        case .safety: ("exclamationmark.shield", theme.stateExecuting)
        case .error: ("xmark.octagon", theme.stateDanger)
        case .system: ("circle.fill", theme.textMuted)
        }

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.14)))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2)
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(entry.timeLabel)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(theme.textMuted)
                if let ms = entry.latencyMs {
                    Text("\(ms)ms")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.auroraIce)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(theme.auroraIce.opacity(0.14)))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.032))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.05), lineWidth: 0.8))
        )
    }

    private var bottomControlDock: some View {
        AuroraCard(theme: theme, padding: 12) {
            VStack(spacing: 10) {
                // Quick Command / Worker Dispatch Input
                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.auroraIce)
                    TextField(controller.t(.workerGoalPlaceholder), text: $manualGoal)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textPrimary)
                        .onSubmit {
                            let goal = manualGoal
                            manualGoal = ""
                            controller.startWorkerTask(goal: goal)
                        }

                    if controller.isWorkerRunning {
                        Button(controller.t(.workerCancel)) {
                            controller.cancelWorkerTask()
                        }
                        .buttonStyle(AuroraPillButtonStyle(tone: .danger, theme: theme))
                    } else {
                        Button(controller.t(.workerDispatch)) {
                            let goal = manualGoal
                            manualGoal = ""
                            controller.startWorkerTask(goal: goal)
                        }
                        .buttonStyle(AuroraPillButtonStyle(tone: .aurora, theme: theme))
                        .disabled(manualGoal.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(theme.inputBackground)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.borderSubtle, lineWidth: 1))
                )

                // Mode Switches + Self-Test Chips + Kbd Hints
                HStack(spacing: 10) {
                    // Guide / Act segmented pill
                    HStack(spacing: 2) {
                        modeChip(controller.t(.modeGuide), active: controller.config.operatingMode == .guide, accent: theme.auroraIce) {
                            if controller.config.operatingMode != .guide { controller.toggleOperatingMode() }
                        }
                        modeChip(controller.t(.modeAct), active: controller.config.operatingMode == .act, accent: theme.stateExecuting) {
                            if controller.config.operatingMode != .act { controller.toggleOperatingMode() }
                        }
                    }
                    .padding(2)
                    .background(Capsule().fill(Color.white.opacity(0.05)))

                    // Toggle / PTT segmented pill
                    HStack(spacing: 2) {
                        modeChip(controller.t(.triggerToggle), active: controller.config.voiceTriggerMode == .toggleSession, accent: theme.auroraViolet) {
                            controller.config.voiceTriggerMode = .toggleSession
                        }
                        modeChip(controller.t(.triggerPTT), active: controller.config.voiceTriggerMode == .pushToTalk, accent: theme.auroraViolet) {
                            controller.config.voiceTriggerMode = .pushToTalk
                        }
                    }
                    .padding(2)
                    .background(Capsule().fill(Color.white.opacity(0.05)))

                    // Dry-run pill toggle
                    Button {
                        controller.setDryRun(!controller.config.dryRun)
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(controller.config.dryRun ? theme.auroraCyan : theme.textMuted)
                                .frame(width: 6, height: 6)
                            Text(controller.t(.dryRun))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))

                    Spacer()

                    // Compact Self-Test Icon Chips
                    HStack(spacing: 6) {
                        Button { controller.runOverlayDemo() } label: { Image(systemName: "viewfinder") }
                            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                            .help(controller.t(.diagOverlay))
                        Button { controller.runScreenCaptureDemo() } label: { Image(systemName: "camera.viewfinder") }
                            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                            .help(controller.t(.diagCapture))
                        Button { controller.runAXInspectionDemo() } label: { Image(systemName: "list.bullet.indent") }
                            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                            .help(controller.t(.diagAX))
                        Button { controller.runHighRiskGateDemo() } label: { Image(systemName: "exclamationmark.shield") }
                            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                            .help(controller.t(.diagHighRisk))
                    }

                    // Raycast-style kbd hint strip
                    HStack(spacing: 5) {
                        KbdBadge("右⌥", theme: theme)
                        Text(controller.t(.kbdPTTLabel))
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.textMuted)
                        KbdBadge("Esc×2", theme: theme)
                        Text(controller.t(.kbdStopLabel))
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.textMuted)
                    }
                }
            }
        }
    }

    private func modeChip(_ title: String, active: Bool, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? theme.textPrimary : theme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(active ? accent.opacity(0.24) : Color.clear)
                        .overlay(Capsule().stroke(active ? accent.opacity(0.5) : Color.clear, lineWidth: 0.8))
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Section 2: Aurora Settings View (Borderless Cards, Zero Legacy Form Chrome)

private struct AuroraSettingsView: View {
    @ObservedObject var controller: SkyAppController
    @State private var geminiKey = ""
    @State private var doubaoArkKey = ""
    @State private var doubaoSpeechToken = ""
    @State private var anthropicKey = ""
    @State private var openAIKey = ""
    private let theme = SkyThemeTokens.auroraGlass

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        sectionHeader(controller.t(.sectionPresets), icon: "sparkles")
                        HStack(spacing: 8) {
                            Button(controller.t(.presetDoubaoFull)) {
                                controller.applyDoubaoFullStackPreset()
                            }
                            .buttonStyle(AuroraPillButtonStyle(
                                tone: (controller.config.liveProvider.kind == .doubao && controller.config.workerProvider.kind == .doubao) ? .aurora : .neutral,
                                theme: theme
                            ))
                            Button(controller.t(.presetHybrid)) {
                                controller.applyHybridPreset()
                            }
                            .buttonStyle(AuroraPillButtonStyle(
                                tone: (controller.config.liveProvider.kind == .gemini && controller.config.workerProvider.kind == .doubao) ? .aurora : .neutral,
                                theme: theme
                            ))
                            Button(controller.t(.presetGeminiFull)) {
                                controller.applyGeminiFullStackPreset()
                            }
                            .buttonStyle(AuroraPillButtonStyle(
                                tone: (controller.config.liveProvider.kind == .gemini && controller.config.workerProvider.kind == .gemini) ? .aurora : .neutral,
                                theme: theme
                            ))
                            Spacer()
                        }
                    }
                }

                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader(controller.t(.sectionLanguage), icon: "globe")
                        settingRow(controller.t(.labelInterfaceLanguage)) {
                            Picker("", selection: Binding(
                                get: { controller.config.appLanguage },
                                set: { controller.setAppLanguage($0) }
                            )) {
                                ForEach(AppLanguage.allCases, id: \.self) { lang in
                                    Text(controller.t(controller.languageKey(lang))).tag(lang)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                        }
                        settingRow(controller.t(.labelVoiceLanguage)) {
                            Picker("", selection: $controller.config.voiceLanguagePreference) {
                                ForEach(VoiceLanguagePreference.allCases, id: \.self) { pref in
                                    Text(controller.t(controller.voiceLanguageKey(pref))).tag(pref)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                        }
                    }
                }

                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader(controller.t(.sectionFastPath), icon: "bolt.horizontal.fill")
                        settingRow(controller.t(.labelLiveProvider)) {
                            Picker("", selection: $controller.config.liveProvider.kind) {
                                Text(ProviderKind.gemini.displayName).tag(ProviderKind.gemini)
                                Text(ProviderKind.doubao.displayName).tag(ProviderKind.doubao)
                            }
                            .labelsHidden()
                            .frame(width: 220)
                            .onChange(of: controller.config.liveProvider.kind) { _, newKind in
                                if newKind == .doubao {
                                    controller.config.liveProvider.model = DoubaoBinaryProtocol.defaultResourceID
                                    controller.config.liveProvider.baseURL = ProviderEndpointConfig.defaultDoubaoRealtimeURL
                                    if controller.config.liveProvider.speaker == nil {
                                        controller.config.liveProvider.speaker = ProviderEndpointConfig.defaultDoubaoSpeaker
                                    }
                                } else {
                                    controller.config.liveProvider.model = "gemini-4-live"
                                    controller.config.liveProvider.baseURL = nil
                                }
                            }
                        }
                        settingRow(controller.t(.labelLiveModel)) {
                            auroraTextField(
                                $controller.config.liveProvider.model,
                                placeholder: controller.config.liveProvider.kind == .doubao ? "volc.speech.dialog" : "gemini-4-live"
                            )
                        }
                        if controller.config.liveProvider.kind == .doubao {
                            settingRow(controller.t(.labelDoubaoAppID)) {
                                auroraTextField(
                                    Binding(
                                        get: { controller.config.liveProvider.appID ?? "" },
                                        set: { controller.config.liveProvider.appID = $0.isEmpty ? nil : $0 }
                                    ),
                                    placeholder: "火山语音控制台 App ID"
                                )
                            }
                            settingRow(controller.t(.labelDoubaoSpeaker)) {
                                auroraTextField(
                                    Binding(
                                        get: { controller.config.liveProvider.speaker ?? "" },
                                        set: { controller.config.liveProvider.speaker = $0.isEmpty ? nil : $0 }
                                    ),
                                    placeholder: ProviderEndpointConfig.defaultDoubaoSpeaker
                                )
                            }
                        }
                        settingRow(controller.t(.labelCustomBaseURL)) {
                            auroraTextField(
                                Binding(
                                    get: { controller.config.liveProvider.baseURL ?? "" },
                                    set: { controller.config.liveProvider.baseURL = $0.isEmpty ? nil : $0 }
                                ),
                                placeholder: controller.config.liveProvider.kind == .doubao
                                    ? ProviderEndpointConfig.defaultDoubaoRealtimeURL
                                    : "https://generativelanguage.googleapis.com"
                            )
                        }
                    }
                }

                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader(controller.t(.sectionSlowPath), icon: "cpu")
                        settingRow(controller.t(.labelWorkerProvider)) {
                            Picker("", selection: $controller.config.workerProvider.kind) {
                                ForEach(ProviderKind.allCases, id: \.self) { kind in
                                    Text(kind.displayName).tag(kind)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)
                            .onChange(of: controller.config.workerProvider.kind) { _, newKind in
                                switch newKind {
                                case .gemini:
                                    controller.config.workerProvider.model = "gemini-3.5-flash-lite"
                                    controller.config.workerProvider.baseURL = nil
                                case .doubao:
                                    controller.config.workerProvider.model = ProviderEndpointConfig.defaultDoubaoArkModel
                                    controller.config.workerProvider.baseURL = ProviderEndpointConfig.defaultDoubaoArkBaseURL
                                case .anthropic:
                                    controller.config.workerProvider.model = "claude-sonnet-4-20250514"
                                    controller.config.workerProvider.baseURL = nil
                                case .openAICompatible:
                                    controller.config.workerProvider.model = "gpt-4.1"
                                }
                            }
                        }
                        settingRow(controller.t(.labelWorkerModelID)) {
                            auroraTextField(
                                $controller.config.workerProvider.model,
                                placeholder: controller.config.workerProvider.kind == .doubao
                                    ? "doubao-1-5-vision-pro-32k-250115 或 ep-xxxx"
                                    : "gemini-3.5-flash-lite"
                            )
                        }
                        settingRow(controller.t(.labelWorkerBaseURL)) {
                            auroraTextField(
                                Binding(
                                    get: { controller.config.workerProvider.baseURL ?? "" },
                                    set: { controller.config.workerProvider.baseURL = $0.isEmpty ? nil : $0 }
                                ),
                                placeholder: controller.config.workerProvider.kind == .doubao
                                    ? ProviderEndpointConfig.defaultDoubaoArkBaseURL
                                    : "OpenRouter / Ollama / Gateway URL"
                            )
                        }
                        HStack(spacing: 8) {
                            Button(
                                controller.isDiscoveringModels
                                    ? (controller.resolvedLanguage == .zhHans ? "正在检测..." : "Checking...")
                                    : (controller.resolvedLanguage == .zhHans ? "检测当前 Key 可用模型" : "Detect Available Models")
                            ) {
                                controller.discoverWorkerModels()
                            }
                            .disabled(controller.isDiscoveringModels)
                            .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))

                            if let hint = controller.modelDiscoveryHint {
                                Text(hint)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(theme.textSecondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                        if !controller.discoveredWorkerModels.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(controller.discoveredWorkerModels, id: \.self) { modelID in
                                        modelChip(modelID)
                                    }
                                }
                            }
                        }
                    }
                }

                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader(controller.t(.sectionAPIKeys), icon: "key.fill")
                        keyRow(controller.t(.keyDoubaoArkLabel), provider: .doubao, text: $doubaoArkKey)
                        secretRow(
                            controller.t(.keyDoubaoSpeechLabel),
                            isConfigured: controller.hasDoubaoSpeechToken(),
                            text: $doubaoSpeechToken
                        ) { value in
                            controller.saveDoubaoSpeechToken(value)
                        }
                        keyRow(controller.t(.keyGeminiLabel), provider: .gemini, text: $geminiKey)
                        keyRow(controller.t(.keyAnthropicLabel), provider: .anthropic, text: $anthropicKey)
                        keyRow(controller.t(.keyOpenAILabel), provider: .openAICompatible, text: $openAIKey)
                    }
                }

                AuroraCard(theme: theme, padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        sectionHeader(controller.t(.sectionAdaptive), icon: "gauge.with.dots.needle.67percent")
                        settingRow(controller.t(.labelFrameDiffThreshold)) {
                            Stepper(value: $controller.config.frameDiffThreshold, in: 1...30, step: 1) {
                                Text("\(Int(controller.config.frameDiffThreshold))")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            }
                        }
                        settingRow(controller.t(.labelStaticHeartbeat)) {
                            Stepper(value: $controller.config.idleHeartbeatSeconds, in: 2...15, step: 1) {
                                Text("\(Int(controller.config.idleHeartbeatSeconds))s")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            }
                        }
                        HStack {
                            Spacer()
                            Button(controller.t(.buttonResetSettings)) {
                                controller.resetConfiguration()
                            }
                            .buttonStyle(AuroraPillButtonStyle(tone: .danger, theme: theme))
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func modelChip(_ modelID: String) -> some View {
        let isSelected = controller.config.workerProvider.model == modelID
        return Button {
            controller.config.workerProvider.model = modelID
        } label: {
            Text(modelID)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(isSelected ? theme.textPrimary : theme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? theme.auroraIce.opacity(0.24) : theme.inputBackground)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(isSelected ? theme.auroraIce.opacity(0.6) : theme.borderSubtle, lineWidth: 0.9)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.auroraIce)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
        }
    }

    private func settingRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            control()
        }
    }

    private func auroraTextField(_ binding: Binding<String>, placeholder: String) -> some View {
        TextField(placeholder, text: binding)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 300)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.inputBackground)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.borderSubtle, lineWidth: 1))
            )
    }

    private func keyRow(_ title: String, provider: ProviderKind, text: Binding<String>) -> some View {
        secretRow(title, isConfigured: controller.hasAPIKey(for: provider), text: text) { value in
            controller.saveAPIKey(value, for: provider)
        }
    }

    private func secretRow(
        _ title: String,
        isConfigured: Bool,
        text: Binding<String>,
        onSave: @escaping (String) -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 265, alignment: .leading)
            SecureField(
                isConfigured ? controller.t(.keyConfiguredPlaceholder) : controller.t(.keyPastePlaceholder),
                text: text
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.inputBackground)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.borderSubtle, lineWidth: 1))
            )
            Button(controller.t(.keySave)) {
                onSave(text.wrappedValue)
                text.wrappedValue = ""
            }
            .buttonStyle(AuroraPillButtonStyle(tone: .neutral, theme: theme))
        }
    }
}

// MARK: - Section 3: Aurora Trace Inspector View

private struct AuroraTracesView: View {
    @ObservedObject var controller: SkyAppController
    @State private var selectedEvent: TraceEvent?
    private let theme = SkyThemeTokens.auroraGlass

    var body: some View {
        HStack(spacing: 12) {
            AuroraCard(theme: theme, padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(controller.t(.traceRecordedSessions))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                        Spacer()
                        Button(controller.t(.traceRefresh)) { controller.refreshTraceSessions() }
                            .buttonStyle(AuroraPillButtonStyle(tone: .subtle, theme: theme))
                    }
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(controller.traceSessions) { session in
                                let active = controller.selectedTraceDirectory == session.directoryURL
                                Button {
                                    controller.loadTraceEvents(from: session.directoryURL)
                                    selectedEvent = nil
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(session.sessionID)
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(theme.textPrimary)
                                            .lineLimit(1)
                                        Text("\(session.eventCount) \(controller.t(.traceEventsSuffix))")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(theme.textSecondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(active ? theme.auroraIce.opacity(0.16) : Color.white.opacity(0.03))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9)
                                                    .stroke(active ? theme.auroraIce.opacity(0.5) : Color.white.opacity(0.05), lineWidth: 1)
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .frame(width: 245)

            AuroraCard(theme: theme, padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(controller.t(.traceTimelineTitle)) (\(controller.selectedTraceEvents.count))")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)

                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(controller.selectedTraceEvents) { event in
                                let chosen = selectedEvent?.id == event.id
                                Button {
                                    selectedEvent = event
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(event.kind.rawValue)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(theme.auroraIce)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2.5)
                                            .background(Capsule().fill(theme.auroraIce.opacity(0.15)))
                                        Text(event.summary)
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.textPrimary)
                                            .lineLimit(2)
                                        Spacer()
                                        if let ms = event.latencyMs {
                                            Text("\(ms)ms")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(theme.textSecondary)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(chosen ? Color.white.opacity(0.09) : Color.white.opacity(0.025))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if let event = selectedEvent,
                       let dir = controller.selectedTraceDirectory,
                       let fileName = event.snapshotFileName {
                        snapshotPreview(url: dir.appendingPathComponent(fileName))
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
    }

    @ViewBuilder
    private func snapshotPreview(url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(controller.t(.traceSnapshotPreview)): \(url.lastPathComponent)")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.auroraCyan)
            if url.pathExtension.lowercased() == "jpg", let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .frame(maxHeight: 200)
            } else if let text = try? String(contentsOf: url, encoding: .utf8) {
                ScrollView {
                    Text(text.prefix(2000))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.28))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.borderSubtle, lineWidth: 1))
        )
    }
}
