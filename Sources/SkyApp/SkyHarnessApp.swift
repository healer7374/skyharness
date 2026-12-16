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
        Window("SkyHarness Control Center", id: "dashboard") {
            ControlCenterView(controller: controller)
                .frame(minWidth: 780, minHeight: 600)
        }

        MenuBarExtra("SkyHarness", systemImage: controller.isLiveSessionActive ? "waveform.circle.fill" : "waveform.circle") {
            Button(controller.isLiveSessionActive ? "Stop Live Session (⌃Space)" : "Start Live Session (⌃Space)") {
                controller.toggleLiveSession()
            }
            Button(controller.hudVisible ? "Hide Floating HUD" : "Show Floating HUD") {
                controller.toggleHUD()
            }
            Button("Switch Mode (\(controller.config.operatingMode == .guide ? "Guide -> Act" : "Act -> Guide"))") {
                controller.toggleOperatingMode()
            }
            Divider()
            Button("Test Overlay Highlight") { controller.runOverlayDemo() }
            Button("Test Screen Capture") { controller.runScreenCaptureDemo() }
            Button("Test AX Tree Inspect") { controller.runAXInspectionDemo() }
            Divider()
            Button("Emergency Stop (Double Esc)") {
                controller.triggerEmergencyStop(source: "Menu bar")
            }
            Button("Quit SkyHarness") {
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
                .tabItem { Label("Live & Control", systemImage: "waveform") }

            ModelsConfigTab(controller: controller)
                .tabItem { Label("Models & Keys", systemImage: "cpu") }

            TraceInspectorTab(controller: controller)
                .tabItem { Label("Trace Inspector", systemImage: "list.bullet.rectangle") }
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
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("SkyHarness macOS")
                    .font(.title2.bold())
                Text("⌃Space: Toggle Live • Right Option: Push-to-Talk • Double Esc: Emergency Stop")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            Picker("Mode", selection: Binding(
                get: { controller.config.operatingMode },
                set: { if $0 != controller.config.operatingMode { controller.toggleOperatingMode() } }
            )) {
                Text("Guide").tag(OperatingMode.guide)
                Text("Act").tag(OperatingMode.act)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)

            Picker("Trigger", selection: $controller.config.voiceTriggerMode) {
                Text("Toggle").tag(VoiceTriggerMode.toggleSession)
                Text("PTT").tag(VoiceTriggerMode.pushToTalk)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)

            Toggle("Dry-Run", isOn: Binding(
                get: { controller.config.dryRun },
                set: { controller.setDryRun($0) }
            ))
            .toggleStyle(.switch)

            Button(controller.isLiveSessionActive ? "Stop Live" : "Start Live") {
                controller.toggleLiveSession()
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.isLiveSessionActive ? .red : .accentColor)
        }
    }

    private var permissionsGroup: some View {
        GroupBox("macOS TCC Permissions") {
            VStack(spacing: 8) {
                permissionRow("Screen Recording (ScreenCaptureKit)", granted: controller.screenRecordingGranted, action: controller.requestScreenRecordingPermission)
                permissionRow("Accessibility (AXUIElement & CGEvent)", granted: controller.accessibilityGranted, action: controller.requestAccessibilityPermission)
                permissionRow("Microphone (AVAudioEngine Hardware AEC)", granted: controller.microphoneGranted, action: controller.requestMicrophonePermission)
                HStack {
                    Spacer()
                    Button("Show/Hide HUD") { controller.toggleHUD() }.controlSize(.small)
                    Button("Refresh Permissions") { controller.refreshPermissions() }.controlSize(.small)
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
                Text("Granted").foregroundStyle(.secondary).font(.caption)
            } else {
                Button("Request", action: action).controlSize(.small)
            }
        }
    }

    private var workerDispatchGroup: some View {
        GroupBox("Slow Path Async Worker Test (\(controller.config.workerProvider.kind.displayName) — \(controller.config.workerProvider.model))") {
            HStack(spacing: 10) {
                TextField("Describe a multi-step desktop goal to test the async Worker...", text: $manualGoal)
                    .textFieldStyle(.roundedBorder)
                if controller.isWorkerRunning {
                    Button("Cancel Worker") {
                        controller.cancelWorkerTask()
                    }
                    .tint(.red)
                } else {
                    Button("Dispatch Task") {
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
        GroupBox("Native Capabilities Self-Test") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button("1. Overlay Highlight") { controller.runOverlayDemo() }
                    Button("2. Privacy Screen Capture") { controller.runScreenCaptureDemo() }
                    Button("3. Inspect AX Tree") { controller.runAXInspectionDemo() }
                    Button("4. High-Risk Confirmation") { controller.runHighRiskGateDemo() }
                    if controller.emergencyStopped || controller.humanTakeoverActive {
                        Button("Clear Stop Lock") { controller.clearStopFlags() }
                            .tint(.green)
                    }
                }
                .buttonStyle(.bordered)

                LabeledContent("Last Capture", value: controller.lastCaptureSummary)
                LabeledContent("Last AX Tree", value: controller.lastAXSummary)
                LabeledContent("Trace Dir", value: controller.traceSessionPath).textSelection(.enabled)
            }
            .padding(6)
        }
    }

    private var logGroup: some View {
        GroupBox("Runtime Event Log") {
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

// MARK: - Tab 2: Models, Custom Endpoints & Keychain Credentials

private struct ModelsConfigTab: View {
    @ObservedObject var controller: SkyAppController
    @State private var geminiKey = ""
    @State private var anthropicKey = ""
    @State private var openAIKey = ""

    var body: some View {
        Form {
            Section("Fast Path — Realtime Front-End (Gemini Live)") {
                TextField("Live Model", text: $controller.config.liveProvider.model)
                TextField("Custom Base URL (optional)", text: Binding(
                    get: { controller.config.liveProvider.baseURL ?? "" },
                    set: { controller.config.liveProvider.baseURL = $0.isEmpty ? nil : $0 }
                ))
            }

            Section("Slow Path — Pluggable Background Worker") {
                Picker("Worker Provider", selection: $controller.config.workerProvider.kind) {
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
                TextField("Worker Model ID", text: $controller.config.workerProvider.model)
                TextField("Custom Base URL (OpenRouter / Ollama / Gateway)", text: Binding(
                    get: { controller.config.workerProvider.baseURL ?? "" },
                    set: { controller.config.workerProvider.baseURL = $0.isEmpty ? nil : $0 }
                ))
            }

            Section("API Keys (macOS Keychain — Env vars override)") {
                keyRow("Gemini (GEMINI_API_KEY)", provider: .gemini, text: $geminiKey)
                keyRow("Anthropic (ANTHROPIC_API_KEY)", provider: .anthropic, text: $anthropicKey)
                keyRow("OpenAI-Compat (OPENAI_API_KEY)", provider: .openAICompatible, text: $openAIKey)
            }

            Section("Adaptive Streaming & Persistence") {
                LabeledContent("Frame Diff Threshold (MAD)") {
                    Stepper(value: $controller.config.frameDiffThreshold, in: 1...30, step: 1) {
                        Text("\(Int(controller.config.frameDiffThreshold))")
                    }
                }
                LabeledContent("Static Idle Heartbeat") {
                    Stepper(value: $controller.config.idleHeartbeatSeconds, in: 2...15, step: 1) {
                        Text("\(Int(controller.config.idleHeartbeatSeconds))s")
                    }
                }
                Button("Reset All Settings to Defaults", role: .destructive) {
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
                controller.hasAPIKey(for: provider) ? "Configured (Keychain or Env)" : "Paste key...",
                text: text
            )
            Button("Save") {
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
                    Text("Recorded Sessions")
                        .font(.headline)
                    Spacer()
                    Button("Refresh") { controller.refreshTraceSessions() }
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
                            Text("\(session.eventCount) events")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(minWidth: 210, maxWidth: 260)

            VStack(alignment: .leading, spacing: 8) {
                Text("Event Timeline (\(controller.selectedTraceEvents.count))")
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
        GroupBox("Snapshot Preview: \(url.lastPathComponent)") {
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
