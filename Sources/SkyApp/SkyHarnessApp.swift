import AppKit
import SkyCore
import SkyTrace
import SwiftUI

@main
struct SkyHarnessApp: App {
    @StateObject private var controller = SkyAppController()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        Window(controller.t(.windowTitle), id: "dashboard") {
            ControlCenterView(controller: controller)
                .frame(minWidth: 820, minHeight: 620)
        }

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
                        if controller.config.appLanguage == lang {
                            Text("✓ \(controller.t(controller.languageKey(lang)))")
                        } else {
                            Text(controller.t(controller.languageKey(lang)))
                        }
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

private struct ControlCenterView: View {
    @ObservedObject var controller: SkyAppController

    var body: some View {
        TabView {
            LiveControlTab(controller: controller)
                .tabItem { Label(controller.t(.tabLiveControl), systemImage: "waveform") }

            ModelsConfigTab(controller: controller)
                .tabItem { Label(controller.t(.tabModelsKeys), systemImage: "cpu") }

            TraceInspectorTab(controller: controller)
                .tabItem { Label(controller.t(.tabTraceInspector), systemImage: "list.bullet.rectangle") }
        }
        .padding(12)
    }
}

// MARK: - Tab 1: Live Session, Permissions & Diagnostics

private struct LiveControlTab: View {
    @ObservedObject var controller: SkyAppController
    @State private var manualGoal = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerBar
                permissionsGroup
                workerDispatchGroup
                diagnosticsGroup
                logGroup
            }
            .padding(8)
        }
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.t(.appTitleMac))
                        .font(.title2.bold())
                    Text(controller.t(.hotkeyHintMac))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()

                // One-click hot-switching language selector right in the header bar
                Picker(controller.t(.labelInterfaceLanguage), selection: Binding(
                    get: { controller.config.appLanguage },
                    set: { controller.setAppLanguage($0) }
                )) {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Text(controller.t(controller.languageKey(lang))).tag(lang)
                    }
                }
                .labelsHidden()
                .frame(width: 112)

                Button(controller.isLiveSessionActive ? controller.t(.stopLive) : controller.t(.startLive)) {
                    controller.toggleLiveSession()
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.isLiveSessionActive ? .red : .accentColor)
            }

            HStack(spacing: 12) {
                Picker("", selection: Binding(
                    get: { controller.config.operatingMode },
                    set: { if $0 != controller.config.operatingMode { controller.toggleOperatingMode() } }
                )) {
                    Text(controller.t(.modeGuide)).tag(OperatingMode.guide)
                    Text(controller.t(.modeAct)).tag(OperatingMode.act)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 165)

                Picker("", selection: $controller.config.voiceTriggerMode) {
                    Text(controller.t(.triggerToggle)).tag(VoiceTriggerMode.toggleSession)
                    Text(controller.t(.triggerPTT)).tag(VoiceTriggerMode.pushToTalk)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 165)

                Toggle(controller.t(.dryRun), isOn: Binding(
                    get: { controller.config.dryRun },
                    set: { controller.setDryRun($0) }
                ))
                .toggleStyle(.switch)

                Spacer()
            }
        }
    }

    private var permissionsGroup: some View {
        GroupBox(controller.t(.sectionPermissions)) {
            VStack(spacing: 8) {
                permissionRow(controller.t(.permScreenRecording), granted: controller.screenRecordingGranted, action: controller.requestScreenRecordingPermission)
                permissionRow(controller.t(.permAccessibility), granted: controller.accessibilityGranted, action: controller.requestAccessibilityPermission)
                permissionRow(controller.t(.permMicrophone), granted: controller.microphoneGranted, action: controller.requestMicrophonePermission)
                HStack {
                    Spacer()
                    Button(controller.t(.showHideHUD)) { controller.toggleHUD() }.controlSize(.small)
                    Button(controller.t(.permRefresh)) { controller.refreshPermissions() }.controlSize(.small)
                }
            }
            .padding(6)
        }
    }

    private func permissionRow(_ title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
            Spacer()
            if granted {
                Text(controller.t(.permGranted)).foregroundStyle(.secondary).font(.caption)
            } else {
                Button(controller.t(.permRequest), action: action).controlSize(.small)
            }
        }
    }

    private var workerDispatchGroup: some View {
        GroupBox("\(controller.t(.sectionWorkerPrefix)) (\(controller.config.workerProvider.kind.displayName) — \(controller.config.workerProvider.model))") {
            HStack(spacing: 10) {
                TextField(controller.t(.workerGoalPlaceholder), text: $manualGoal)
                    .textFieldStyle(.roundedBorder)
                if controller.isWorkerRunning {
                    Button(controller.t(.workerCancel)) {
                        controller.cancelWorkerTask()
                    }
                    .tint(.red)
                } else {
                    Button(controller.t(.workerDispatch)) {
                        let goal = manualGoal
                        manualGoal = ""
                        controller.startWorkerTask(goal: goal)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(manualGoal.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(6)
        }
    }

    private var diagnosticsGroup: some View {
        GroupBox(controller.t(.sectionDiagnostics)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(controller.t(.diagOverlay)) { controller.runOverlayDemo() }
                    Button(controller.t(.diagCapture)) { controller.runScreenCaptureDemo() }
                    Button(controller.t(.diagAX)) { controller.runAXInspectionDemo() }
                    Button(controller.t(.diagHighRisk)) { controller.runHighRiskGateDemo() }
                    if controller.emergencyStopped || controller.humanTakeoverActive {
                        Button(controller.t(.diagClearStopLock)) { controller.clearStopFlags() }
                            .tint(.green)
                    }
                }
                .buttonStyle(.bordered)

                LabeledContent(
                    controller.t(.diagLastCapture),
                    value: controller.lastCaptureSummary.isEmpty ? controller.t(.diagNotCaptured) : controller.lastCaptureSummary
                )
                LabeledContent(
                    controller.t(.diagLastAX),
                    value: controller.lastAXSummary.isEmpty ? controller.t(.diagNotInspected) : controller.lastAXSummary
                )
                LabeledContent(controller.t(.diagTraceDir), value: controller.traceSessionPath)
                    .textSelection(.enabled)
            }
            .padding(6)
        }
    }

    private var logGroup: some View {
        GroupBox(controller.t(.sectionEventLog)) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(controller.statusLog.prefix(15).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(6)
        }
    }
}

// MARK: - Tab 2: Models, Language, Custom Endpoints & Keychain Credentials

private struct ModelsConfigTab: View {
    @ObservedObject var controller: SkyAppController
    @State private var geminiKey = ""
    @State private var anthropicKey = ""
    @State private var openAIKey = ""

    var body: some View {
        Form {
            Section(controller.t(.sectionLanguage)) {
                Picker(controller.t(.labelInterfaceLanguage), selection: Binding(
                    get: { controller.config.appLanguage },
                    set: { controller.setAppLanguage($0) }
                )) {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Text(controller.t(controller.languageKey(lang))).tag(lang)
                    }
                }

                Picker(controller.t(.labelVoiceLanguage), selection: $controller.config.voiceLanguagePreference) {
                    ForEach(VoiceLanguagePreference.allCases, id: \.self) { pref in
                        Text(controller.t(controller.voiceLanguageKey(pref))).tag(pref)
                    }
                }
            }

            Section(controller.t(.sectionFastPath)) {
                TextField(controller.t(.labelLiveModel), text: $controller.config.liveProvider.model)
                TextField(controller.t(.labelCustomBaseURL), text: Binding(
                    get: { controller.config.liveProvider.baseURL ?? "" },
                    set: { controller.config.liveProvider.baseURL = $0.isEmpty ? nil : $0 }
                ))
            }

            Section(controller.t(.sectionSlowPath)) {
                Picker(controller.t(.labelWorkerProvider), selection: $controller.config.workerProvider.kind) {
                    ForEach(ProviderKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: controller.config.workerProvider.kind) { _, newKind in
                    switch newKind {
                    case .gemini:
                        controller.config.workerProvider.model = "gemini-4-hydrogen"
                    case .anthropic:
                        controller.config.workerProvider.model = "claude-sonnet-4-20250514"
                    case .openAICompatible:
                        controller.config.workerProvider.model = "gpt-4.1"
                    }
                }
                TextField(controller.t(.labelWorkerModelID), text: $controller.config.workerProvider.model)
                TextField(controller.t(.labelWorkerBaseURL), text: Binding(
                    get: { controller.config.workerProvider.baseURL ?? "" },
                    set: { controller.config.workerProvider.baseURL = $0.isEmpty ? nil : $0 }
                ))
            }

            Section(controller.t(.sectionAPIKeys)) {
                keyRow(controller.t(.keyGeminiLabel), provider: .gemini, text: $geminiKey)
                keyRow(controller.t(.keyAnthropicLabel), provider: .anthropic, text: $anthropicKey)
                keyRow(controller.t(.keyOpenAILabel), provider: .openAICompatible, text: $openAIKey)
            }

            Section(controller.t(.sectionAdaptive)) {
                LabeledContent(controller.t(.labelFrameDiffThreshold)) {
                    Stepper(value: $controller.config.frameDiffThreshold, in: 1...30, step: 1) {
                        Text("\(Int(controller.config.frameDiffThreshold))")
                    }
                }
                LabeledContent(controller.t(.labelStaticHeartbeat)) {
                    Stepper(value: $controller.config.idleHeartbeatSeconds, in: 2...15, step: 1) {
                        Text("\(Int(controller.config.idleHeartbeatSeconds))s")
                    }
                }
                Button(controller.t(.buttonResetSettings), role: .destructive) {
                    controller.resetConfiguration()
                }
            }
        }
        .formStyle(.grouped)
    }

    private func keyRow(_ title: String, provider: ProviderKind, text: Binding<String>) -> some View {
        HStack {
            Text(title).frame(width: 220, alignment: .leading)
            SecureField(
                controller.hasAPIKey(for: provider) ? controller.t(.keyConfiguredPlaceholder) : controller.t(.keyPastePlaceholder),
                text: text
            )
            Button(controller.t(.keySave)) {
                controller.saveAPIKey(text.wrappedValue, for: provider)
                text.wrappedValue = ""
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Tab 3: Built-in Trace Inspector (M4)

private struct TraceInspectorTab: View {
    @ObservedObject var controller: SkyAppController
    @State private var selectedEvent: TraceEvent?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(controller.t(.traceRecordedSessions))
                        .font(.headline)
                    Spacer()
                    Button(controller.t(.traceRefresh)) { controller.refreshTraceSessions() }
                        .controlSize(.small)
                }
                List(controller.traceSessions) { session in
                    Button {
                        controller.loadTraceEvents(from: session.directoryURL)
                        selectedEvent = nil
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.sessionID)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                            Text("\(session.eventCount) \(controller.t(.traceEventsSuffix))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(minWidth: 210, maxWidth: 260)

            VStack(alignment: .leading, spacing: 8) {
                Text("\(controller.t(.traceTimelineTitle)) (\(controller.selectedTraceEvents.count))")
                    .font(.headline)
                List(controller.selectedTraceEvents) { event in
                    Button {
                        selectedEvent = event
                    } label: {
                        HStack {
                            Text(event.kind.rawValue)
                                .font(.system(.caption2, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            Text(event.summary)
                                .font(.caption)
                                .lineLimit(2)
                            Spacer()
                            if let ms = event.latencyMs {
                                Text("\(ms)ms")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }

                if let event = selectedEvent,
                   let dir = controller.selectedTraceDirectory,
                   let fileName = event.snapshotFileName {
                    snapshotPreview(url: dir.appendingPathComponent(fileName))
                }
            }
        }
    }

    @ViewBuilder
    private func snapshotPreview(url: URL) -> some View {
        GroupBox("\(controller.t(.traceSnapshotPreview)): \(url.lastPathComponent)") {
            if url.pathExtension.lowercased() == "jpg", let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 220)
            } else if let text = try? String(contentsOf: url, encoding: .utf8) {
                ScrollView {
                    Text(text.prefix(2000))
                        .font(.system(.caption2, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
        }
    }
}
