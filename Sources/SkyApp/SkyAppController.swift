import AppKit
import Combine
import Foundation
import SkyControl
import SkyCore
import SkyLive
import SkyOverlay
import SkyTrace
import SkyVision
import SkyWorker

public enum TimelineEntryKind: String, Sendable {
    case voice
    case action
    case annotation
    case safety
    case error
    case system
}

public struct TimelineEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let timeLabel: String
    public let kind: TimelineEntryKind
    public let title: String
    public let detail: String?
    public let latencyMs: Int?

    public init(
        id: String = UUID().uuidString,
        timeLabel: String,
        kind: TimelineEntryKind,
        title: String,
        detail: String? = nil,
        latencyMs: Int? = nil
    ) {
        self.id = id
        self.timeLabel = timeLabel
        self.kind = kind
        self.title = title
        self.detail = detail
        self.latencyMs = latencyMs
    }
}

@MainActor
public final class SkyAppController: ObservableObject {
    @Published public var config = SkyConfiguration()
    @Published public var screenRecordingGranted = false
    @Published public var accessibilityGranted = false
    @Published public var microphoneGranted = false
    @Published public var isLiveSessionActive = false
    @Published public var isWorkerRunning = false
    @Published public var emergencyStopped = false
    @Published public var humanTakeoverActive = false
    @Published public var hudVisible = false
    @Published public var currentSessionState: LiveSessionState = .idle
    @Published public var currentSubtitle: String = ""
    @Published public var currentAudioLevel: Double = 0.0
    @Published public var activeConfirmation: PendingConfirmationPrompt?
    @Published public var activeErrorBanner: String?
    @Published public var timeline: [TimelineEntry] = []
    @Published public var statusLog: [String] = []
    @Published public var lastCaptureSummary: String = ""
    @Published public var lastAXSummary: String = ""
    @Published public var traceSessionPath: String = ""
    @Published public var traceSessions: [TraceSessionSummary] = []
    @Published public var selectedTraceEvents: [TraceEvent] = []
    @Published public var selectedTraceDirectory: URL?
    @Published public var discoveredWorkerModels: [String] = []
    @Published public var isDiscoveringModels: Bool = false
    @Published public var modelDiscoveryHint: String?

    public var allPermissionsGranted: Bool {
        screenRecordingGranted && accessibilityGranted && microphoneGranted
    }

    public func clearTimeline() {
        timeline.removeAll()
    }

    public func dismissErrorBanner() {
        activeErrorBanner = nil
    }

    public var resolvedLanguage: ResolvedLanguage {
        config.appLanguage.resolved()
    }

    public func t(_ key: L10n.Key) -> String {
        L10n.text(key, language: resolvedLanguage)
    }

    public func setAppLanguage(_ lang: AppLanguage) {
        config.appLanguage = lang
        let resolved = lang.resolved()
        hudController.viewModel.language = resolved
        if !isLiveSessionActive && !emergencyStopped && !humanTakeoverActive {
            hudController.viewModel.subtitle = L10n.text(.hudReady, language: resolved)
        }
        appendLog(resolved == .zhHans ? "界面语言已切换为 \(t(languageKey(lang)))" : "Interface language -> \(lang.rawValue)")
    }

    public func languageKey(_ lang: AppLanguage) -> L10n.Key {
        switch lang {
        case .system: return .langSystem
        case .zhHans: return .langZhHans
        case .en: return .langEn
        }
    }

    public func voiceLanguageKey(_ pref: VoiceLanguagePreference) -> L10n.Key {
        switch pref {
        case .followUI: return .voiceLangFollowUI
        case .autoDetect: return .voiceLangAutoDetect
        case .zhHans: return .voiceLangZhHans
        case .en: return .voiceLangEn
        }
    }

    public let hudController = FloatingHUDController()
    public let overlayController = AnnotationOverlayController()

    private let captureService = ScreenCaptureService()
    private let frameRefreshSignal = FrameRefreshSignal()
    private let configStore = ConfigurationStore()
    private nonisolated let axInspector = AccessibilityInspector()
    private let safetyEngine = SafetyPolicyEngine()
    private let credentialStore = KeychainCredentialStore()
    private let audioPipeline = VoiceAudioPipeline()
    private let workerRunner = WorkerTaskRunner()
    private let hotkeyManager = GlobalHotkeyManager()
    private let interruptCoordinator: SafetyInterruptCoordinator
    private let interruptMonitor: GlobalInterruptMonitor
    private let inputExecutor: InputExecutor
    private var cancellables: Set<AnyCancellable> = []

    private static let idleAutoSleepSeconds: TimeInterval = 180.0

    private var traceRecorder: TraceRecorder?
    private var liveClient: (any RealtimeSessionProvider)?
    private var liveEventTask: Task<Void, Never>?
    private var audioSendTask: Task<Void, Never>?
    private var audioSendContinuation: AsyncStream<Data>.Continuation?
    private var videoStreamTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var activeWorkerRunID: UUID?
    private var workspaceAppObserver: NSObjectProtocol?
    private var idleWatchdogTask: Task<Void, Never>?
    private var lastVoiceActivityAt = Date()
    private var liveOutputSuppression = LiveOutputSuppressionState()
    private var suppressLiveModelOutput: Bool {
        get { liveOutputSuppression.isSuppressed }
        set { liveOutputSuppression = LiveOutputSuppressionState(isSuppressed: newValue) }
    }
    private var latestGeometry: DisplayGeometry
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var pendingUserTranscript: String = ""
    private var pendingAITranscript: String = ""

    public init() {
        let loadedConfig = configStore.load()
        self.config = loadedConfig

        let bounds = CGDisplayBounds(CGMainDisplayID())
        self.latestGeometry = DisplayGeometry(
            displayID: CGMainDisplayID(),
            globalFrame: ScreenRect(bounds),
            scaleFactor: 2.0
        )

        let coordinator = SafetyInterruptCoordinator(
            doubleEscIntervalMs: loadedConfig.doubleEscIntervalMs,
            takeoverThresholdPt: loadedConfig.takeoverMoveThresholdPt
        )
        self.interruptCoordinator = coordinator
        self.interruptMonitor = GlobalInterruptMonitor(coordinator: coordinator)
        self.inputExecutor = InputExecutor(syntheticObserver: coordinator)

        configureCallbacks()
        bindConfigPersistence()
        refreshPermissions()
        setupTraceRecorder()
        refreshTraceSessions()
        interruptMonitor.start()
        hotkeyManager.start()
        appendLog("SkyHarness ready (config loaded from \(configStore.fileURL.lastPathComponent)).")
    }

    private func bindConfigPersistence() {
        $config
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] updated in
                guard let self else { return }
                try? self.configStore.save(updated)
            }
            .store(in: &cancellables)
    }

    public func resetConfiguration() {
        try? configStore.reset()
        config = SkyConfiguration()
        hudController.viewModel.language = resolvedLanguage
        hudController.viewModel.operatingMode = config.operatingMode
        hudController.viewModel.dryRun = config.dryRun
        hudController.viewModel.subtitle = t(.hudReady)
        appendLog(resolvedLanguage == .zhHans ? "已恢复全部默认设置。" : "Configuration reset to defaults.")
    }

    private func configureCallbacks() {
        interruptMonitor.onEmergencyStop = { [weak self] in
            self?.triggerEmergencyStop(source: "Double-Esc hotkey")
        }
        interruptMonitor.onHumanTakeover = { [weak self] in
            self?.triggerHumanTakeover()
        }

        hotkeyManager.onToggleSession = { [weak self] in
            self?.toggleLiveSession()
        }
        hotkeyManager.onPushToTalkChanged = { [weak self] isPressed in
            self?.handlePushToTalk(isPressed: isPressed)
        }

        let vm = hudController.viewModel
        vm.language = resolvedLanguage
        vm.subtitle = t(.hudReady)
        vm.operatingMode = config.operatingMode
        vm.dryRun = config.dryRun
        currentSubtitle = vm.subtitle

        vm.$sessionState
            .sink { [weak self] state in
                self?.currentSessionState = state
                if state.visualPhase == .standby {
                    self?.currentAudioLevel = 0.0
                    self?.hudController.viewModel.audioLevel = 0.0
                }
            }
            .store(in: &cancellables)
        vm.$subtitle
            .sink { [weak self] text in self?.currentSubtitle = text }
            .store(in: &cancellables)
        vm.$pendingConfirmation
            .sink { [weak self] prompt in self?.activeConfirmation = prompt }
            .store(in: &cancellables)

        audioPipeline.setOnAudioLevel { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isLiveSessionActive else { return }
                let clamped = Double(min(max(level, 0), 1))
                self.currentAudioLevel = clamped
                self.hudController.viewModel.audioLevel = clamped
            }
        }
        vm.onToggleMode = { [weak self] in
            self?.toggleOperatingMode()
        }
        vm.onEmergencyStop = { [weak self] in
            self?.triggerEmergencyStop(source: "HUD button")
        }
        vm.onToggleSession = { [weak self] in
            self?.toggleLiveSession()
        }
        vm.onApproveConfirmation = { [weak self] in
            self?.resolveConfirmation(approved: true)
        }
        vm.onDenyConfirmation = { [weak self] in
            self?.resolveConfirmation(approved: false)
        }

        audioPipeline.setOnPlaybackIdle { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isLiveSessionActive else { return }
                if self.hudController.viewModel.sessionState == .speaking {
                    self.hudController.viewModel.sessionState = .listening
                    self.hudController.viewModel.subtitle = self.config.voiceTriggerMode == .pushToTalk
                        ? self.t(.hudListeningPTT)
                        : self.t(.hudListening)
                }
            }
        }
    }

    private func setupTraceRecorder() {
        guard config.traceEnabled else { return }
        do {
            let recorder = try TraceRecorder(baseDirectory: TraceRecorder.defaultBaseDirectory())
            self.traceRecorder = recorder
            self.traceSessionPath = recorder.sessionDirectory.path
            Task {
                _ = try? await recorder.record(
                    kind: .sessionStarted,
                    summary: "SkyHarness session started (mode=\(config.operatingMode.rawValue))"
                )
            }
        } catch {
            appendLog("Trace recorder init failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Live Realtime Session (M2)

    public func toggleLiveSession() {
        if isLiveSessionActive {
            stopLiveSession()
        } else {
            startLiveSession()
        }
    }

    public func startLiveSession() {
        guard !isLiveSessionActive else { return }
        refreshPermissions()
        emergencyStopped = false
        humanTakeoverActive = false

        if !hudVisible {
            toggleHUD()
        }
        overlayController.attach()

        let client = RealtimeSessionFactory.makeProvider(
            config: config.liveProvider,
            credentialStore: credentialStore
        )
        self.liveClient = client
        self.isLiveSessionActive = true
        self.suppressLiveModelOutput = false
        self.markVoiceActivity()
        hudController.viewModel.language = resolvedLanguage
        hudController.viewModel.sessionState = .connecting
        hudController.viewModel.subtitle = t(.hudConnecting)
        appendLog("Connecting to \(config.liveProvider.kind.displayName) Live (\(config.liveProvider.model))...")

        liveEventTask = Task { [weak self] in
            guard let self else { return }
            do {
                let instruction = self.buildEnrichedSystemInstruction()
                try await client.connect(systemInstruction: instruction)

                let initiallyMuted = self.config.voiceTriggerMode == .pushToTalk
                let (audioStream, audioContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(24))
                self.audioSendContinuation = audioContinuation
                self.audioSendTask?.cancel()
                self.audioSendTask = Task {
                    for await pcmChunk in audioStream {
                        if Task.isCancelled { break }
                        try? await client.sendAudioPCM(pcmChunk)
                    }
                }
                let aecKind = try self.audioPipeline.start(
                    initiallyMuted: initiallyMuted,
                    monitoringMode: self.config.audioMonitoringMode
                ) { pcmChunk in
                    audioContinuation.yield(pcmChunk)
                }

                if client.supportsNativeVision {
                    self.startVideoStream(to: client)
                } else {
                    self.startWorkspaceAppObserver(for: client)
                }
                self.markVoiceActivity()
                self.startIdleWatchdog()
                self.activeErrorBanner = nil
                self.hudController.viewModel.sessionState = .listening
                self.hudController.viewModel.subtitle = initiallyMuted
                    ? self.t(.hudListeningPTT)
                    : self.t(.hudListening)
                let aecLabel = aecKind == .hardwareVPIO
                    ? (self.resolvedLanguage == .zhHans ? "硬件回声消除" : "Hardware AEC")
                    : (self.resolvedLanguage == .zhHans ? "自适应软件回声门控" : "Adaptive Echo Gate")
                self.appendTimeline(
                    .system,
                    title: self.resolvedLanguage == .zhHans ? "实时语音已连接" : "Realtime Voice Connected",
                    detail: "\(self.config.liveProvider.kind.displayName) · \(self.config.liveProvider.model) · \(aecLabel)"
                )
                self.appendLog("\(self.config.liveProvider.kind.displayName) live connected (\(aecKind.rawValue)).")

                for await event in client.events {
                    if Task.isCancelled { break }
                    await self.handleLiveEvent(event, client: client)
                }
            } catch {
                self.activeErrorBanner = error.localizedDescription
                self.appendTimeline(.error, title: "Live Error", detail: error.localizedDescription)
                self.appendLog("Live session error: \(error.localizedDescription)")
                self.recordTrace(kind: .error, summary: error.localizedDescription)
                self.hudController.viewModel.subtitle = "Error: \(error.localizedDescription)"
                self.stopLiveSession()
            }
        }
    }

    public func stopLiveSession() {
        suppressLiveModelOutput = false
        idleWatchdogTask?.cancel()
        idleWatchdogTask = nil
        stopWorkspaceAppObserver()
        flushTranscriptBuffers(userOnly: false)
        liveEventTask?.cancel()
        liveEventTask = nil
        audioSendContinuation?.finish()
        audioSendContinuation = nil
        audioSendTask?.cancel()
        audioSendTask = nil
        videoStreamTask?.cancel()
        videoStreamTask = nil
        audioPipeline.stop()

        if let client = liveClient {
            Task { await client.disconnect() }
            liveClient = nil
        }

        isLiveSessionActive = false
        currentAudioLevel = 0.0
        hudController.viewModel.audioLevel = 0.0
        if !emergencyStopped && !humanTakeoverActive {
            hudController.viewModel.sessionState = .idle
            hudController.viewModel.subtitle = t(.hudReady)
        }
        appendLog("Live session stopped.")
        recordTrace(kind: .sessionEnded, summary: "Live session stopped")
        refreshTraceSessions()
    }

    private func startVideoStream(to client: any RealtimeSessionProvider) {
        videoStreamTask?.cancel()
        let scope = config.privacy.captureScope
        let privacy = config.privacy
        let stream = captureService.frameStream(
            scope: scope,
            privacy: privacy,
            fps: 1.0,
            maxDimension: 1024,
            jpegQuality: 0.65,
            changeThreshold: config.frameDiffThreshold,
            idleHeartbeatSeconds: config.idleHeartbeatSeconds,
            refreshSignal: frameRefreshSignal
        )

        videoStreamTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await frame in stream {
                    if Task.isCancelled { break }
                    let geom = frame.metadata.displayGeometry
                    if geom != self.latestGeometry {
                        self.latestGeometry = geom
                        self.overlayController.attach(to: geom)
                    }
                    try? await client.sendVideoFrameJPEG(frame.jpegData)
                }
            } catch {
                self.appendLog("Screen stream stopped: \(error.localizedDescription)")
            }
        }
    }

    private func markVoiceActivity() {
        lastVoiceActivityAt = Date()
    }

    private func startIdleWatchdog() {
        idleWatchdogTask?.cancel()
        idleWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self, self.isLiveSessionActive else { break }
                let idleSeconds = Date().timeIntervalSince(self.lastVoiceActivityAt)
                if idleSeconds >= Self.idleAutoSleepSeconds
                    && !self.isWorkerRunning
                    && self.activeConfirmation == nil {
                    self.appendTimeline(
                        .system,
                        title: self.resolvedLanguage == .zhHans
                            ? "语音已自动休眠（3 分钟无交互）"
                            : "Voice Auto-Paused (3m Idle)",
                        detail: self.resolvedLanguage == .zhHans
                            ? "已省流挂起，按 ⌃Space 随时唤醒"
                            : "Press ⌃Space anytime to resume"
                    )
                    self.appendLog("Voice auto-paused after \(Int(idleSeconds))s of inactivity.")
                    self.stopLiveSession()
                    break
                }
            }
        }
    }

    private func startWorkspaceAppObserver(for client: any RealtimeSessionProvider) {
        stopWorkspaceAppObserver()
        workspaceAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isLiveSessionActive else { return }
                let enriched = self.buildEnrichedSystemInstruction()
                await client.updateSystemContext(enriched)
            }
        }
    }

    private func stopWorkspaceAppObserver() {
        if let token = workspaceAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            workspaceAppObserver = nil
        }
    }

    private func buildLiveDesktopDigest(axSnapshot: AXWindowSnapshot? = nil) -> String {
        let excludedBundleIDs = Set(config.privacy.excludedBundleIDs.map { $0.lowercased() })
        var seenApps = Set<String>()
        var runningAppNames: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            if let bundleID = app.bundleIdentifier?.lowercased(), excludedBundleIDs.contains(bundleID) {
                continue
            }
            if let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty,
               seenApps.insert(name).inserted {
                runningAppNames.append(name)
            }
        }

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let frontmostBundleLower = frontmostApp?.bundleIdentifier?.lowercased()
        let isFrontmostExcluded = frontmostBundleLower.map { excludedBundleIDs.contains($0) } ?? false

        let resolvedSnapshot: AXWindowSnapshot?
        if isFrontmostExcluded {
            resolvedSnapshot = nil
        } else if let candidate = axSnapshot {
            if let snapshotBundle = candidate.bundleIdentifier?.lowercased(),
               excludedBundleIDs.contains(snapshotBundle) {
                resolvedSnapshot = nil
            } else {
                resolvedSnapshot = candidate
            }
        } else {
            // Never perform synchronous cross-process AX IPC walks on `@MainActor`.
            resolvedSnapshot = nil
        }

        var visibleLabels: [String] = []
        if let root = resolvedSnapshot?.root {
            let nonSecureNodes = root.flattened().filter { !$0.isSecureTextField }
            let labeledNodes = nonSecureNodes.filter {
                !($0.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !($0.descriptionText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !($0.valuePreview ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let candidates = labeledNodes.isEmpty ? nonSecureNodes : labeledNodes
            var seenLabels = Set<String>()
            for node in candidates {
                let normalized = node.searchableLabel
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !normalized.isEmpty else { continue }
                let concise = normalized.count > 60 ? String(normalized.prefix(60)) + "…" : normalized
                if seenLabels.insert(concise).inserted {
                    visibleLabels.append(concise)
                    if visibleLabels.count >= 15 {
                        break
                    }
                }
            }
        }

        let isZh = resolvedLanguage == .zhHans
        var lines: [String] = []
        let appsSummary = runningAppNames.isEmpty
            ? (isZh ? "无" : "None")
            : runningAppNames.joined(separator: isZh ? "、" : ", ")
        lines.append(isZh ? "已打开应用: \(appsSummary)" : "Open Apps: \(appsSummary)")

        if isFrontmostExcluded {
            lines.append(isZh ? "前台窗口: [隐私规则已屏蔽]" : "Frontmost Window: [Excluded by privacy policy]")
        } else if let snapshot = resolvedSnapshot {
            let rawTitle = snapshot.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let windowTitle = rawTitle.isEmpty ? (isZh ? "未命名窗口" : "Untitled") : rawTitle
            lines.append(
                isZh
                    ? "前台窗口: \(snapshot.appName) — \"\(windowTitle)\""
                    : "Frontmost Window: \(snapshot.appName) — \"\(windowTitle)\""
            )
            if !visibleLabels.isEmpty {
                let joined = visibleLabels.joined(separator: " | ")
                lines.append(isZh ? "可见界面元素: \(joined)" : "Visible Elements: \(joined)")
            }
        } else if let frontName = frontmostApp?.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !frontName.isEmpty {
            lines.append(isZh ? "前台应用: \(frontName)" : "Frontmost App: \(frontName)")
        }

        return lines.joined(separator: "\n")
    }

    private func buildEnrichedSystemInstruction() -> String {
        let base = GeminiLiveClient.defaultSystemInstruction(
            mode: config.operatingMode,
            uiLanguage: resolvedLanguage,
            voicePreference: config.voiceLanguagePreference
        )
        return "\(base)\n[实时桌面窗口快照]\n\(buildLiveDesktopDigest())"
    }

    private func handlePushToTalk(isPressed: Bool) {
        guard isLiveSessionActive, config.voiceTriggerMode == .pushToTalk else { return }
        markVoiceActivity()
        audioPipeline.setInputMuted(!isPressed)
        hudController.viewModel.subtitle = isPressed
            ? t(.hudSpeakingPTT)
            : t(.hudListeningPTT)
        if isPressed {
            Task { await frameRefreshSignal.requestImmediateFrame() }
        }
        if let client = liveClient {
            Task {
                try? await client.sendActivitySignal(active: isPressed)
            }
        }
    }

    private func handleLiveEvent(_ event: RealtimeSessionEvent, client: any RealtimeSessionProvider) async {
        switch event {
        case .connected:
            hudController.viewModel.sessionState = .listening
            await frameRefreshSignal.requestImmediateFrame()

        case .reconnecting(let attempt, let delay):
            hudController.viewModel.sessionState = .reconnecting
            hudController.viewModel.subtitle = "Reconnecting (#\(attempt)) in \(Int(delay))s..."
            appendLog("Realtime voice reconnecting (attempt \(attempt), backoff \(Int(delay))s)...")

        case .sessionResumptionHandleUpdated:
            appendLog("Updated Gemini Live session resumption handle.")

        case .serverGoAway(let seconds):
            let desc = seconds.map { "\(Int($0))s" } ?? "soon"
            appendLog("Gemini Live server goAway received (timeLeft: \(desc)); preparing seamless reconnect.")

        case .audioOutputPCM(let pcm24k):
            guard !suppressLiveModelOutput else { return }
            markVoiceActivity()
            hudController.viewModel.sessionState = .speaking
            audioPipeline.enqueueOutputPCM24k(pcm24k)

        case .inputTranscript(let text, let isFinal):
            markVoiceActivity()
            pendingUserTranscript += text
            hudController.viewModel.subtitle = "\(resolvedLanguage == .zhHans ? "你" : "You"): \(pendingUserTranscript)"
            await frameRefreshSignal.requestImmediateFrame()
            if isFinal {
                let finalizedUtterance = pendingUserTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                flushTranscriptBuffers(userOnly: true)
                if !client.supportsNativeVision && !finalizedUtterance.isEmpty {
                    await routeSpokenIntentToWorker(finalizedUtterance, notifyClient: client)
                }
            }

        case .outputTranscript(let text, let isFinal):
            guard !suppressLiveModelOutput else { return }
            markVoiceActivity()
            flushTranscriptBuffers(userOnly: true)
            pendingAITranscript += text
            hudController.viewModel.subtitle = pendingAITranscript
            if isFinal {
                flushTranscriptBuffers(userOnly: false)
            }

        case .turnCompleted:
            if suppressLiveModelOutput {
                pendingAITranscript = ""
            } else {
                flushTranscriptBuffers(userOnly: false)
            }

        case .interrupted:
            liveOutputSuppression.handleInterrupted(isWorkerRunning: isWorkerRunning)
            flushTranscriptBuffers(userOnly: isWorkerRunning)
            if isWorkerRunning {
                pendingAITranscript = ""
            }
            audioPipeline.flushPlayback()
            hudController.viewModel.sessionState = isWorkerRunning ? .runningWorkerTask : .listening
            hudController.viewModel.subtitle = t(.hudInterrupted)
            await frameRefreshSignal.requestImmediateFrame()
            appendLog("Voice barge-in detected; flushed audio playback.")

        case .toolCallRequested(let call):
            await handleToolCall(call, client: client)

        case .disconnected(let reason):
            appendLog("Live disconnected: \(reason ?? "closed")")
            if isLiveSessionActive {
                stopLiveSession()
            }

        case .error(let message):
            appendLog("Live error: \(message)")
            recordTrace(kind: .error, summary: message)
        }
    }

    // MARK: - Fast Path & Slow Path Dispatch (M2 + M3)

    private func routeSpokenIntentToWorker(_ utterance: String, notifyClient: any RealtimeSessionProvider) async {
        let intent = DesktopVoiceIntentRouter.route(
            utterance: utterance,
            isAwaitingConfirmation: activeConfirmation != nil,
            isWorkerRunning: isWorkerRunning
        )
        if liveOutputSuppression.applyRoutedIntent(intent) {
            pendingAITranscript = ""
            audioPipeline.flushPlayback()
        }
        switch intent {
        case .none:
            break
        case .confirm(let approved):
            resolveConfirmation(approved: approved)
        case .cancelWorker:
            cancelWorkerTask()
        case .steerWorker(let note):
            await workerRunner.steer(note)
            appendLog("Steered active worker task from voice: \(note)")
        case .dispatchWorker(let goal):
            startWorkerTask(goal: goal, notifyClient: notifyClient)
        }
    }

    private func handleToolCall(_ call: RealtimeToolCall, client: any RealtimeSessionProvider) async {
        appendLog("Live tool call: \(call.name)")
        do {
            let command = try FastPathToolDispatcher.parse(call)
            switch command {
            case .controlAction(let action):
                hudController.viewModel.sessionState = .executingFastAction
                let resultMessage = await executeGuardedFastAction(action, intent: call.name)
                try? await client.sendToolResponse(
                    RealtimeToolResponse(callID: call.id, name: call.name, outputJSON: resultMessage)
                )
                if isLiveSessionActive {
                    hudController.viewModel.sessionState = .listening
                }

            case .dispatchTask(let goal):
                startWorkerTask(goal: goal, notifyClient: client)
                try? await client.sendToolResponse(
                    RealtimeToolResponse(
                        callID: call.id,
                        name: call.name,
                        outputJSON: "{\"status\":\"dispatched\",\"goal\":\"\(goal)\"}"
                    )
                )

            case .steerTask(let instruction):
                await workerRunner.steer(instruction)
                appendLog("Steered active worker task: \(instruction)")
                try? await client.sendToolResponse(
                    RealtimeToolResponse(callID: call.id, name: call.name, outputJSON: "{\"status\":\"steered\"}")
                )

            case .cancelTask:
                cancelWorkerTask()
                try? await client.sendToolResponse(
                    RealtimeToolResponse(callID: call.id, name: call.name, outputJSON: "{\"status\":\"cancelled\"}")
                )

            case .confirmPendingAction(let approved):
                resolveConfirmation(approved: approved)
                try? await client.sendToolResponse(
                    RealtimeToolResponse(
                        callID: call.id,
                        name: call.name,
                        outputJSON: "{\"confirmed\":\(approved)}"
                    )
                )
            }
        } catch {
            appendLog("Tool dispatch failed: \(error.localizedDescription)")
            try? await client.sendToolResponse(
                RealtimeToolResponse(
                    callID: call.id,
                    name: call.name,
                    outputJSON: "{\"error\":\"\(error.localizedDescription)\"}",
                    isError: true
                )
            )
        }
    }

    private func executeGuardedFastAction(_ action: ControlAction, intent: String) async -> String {
        if case .clearAnnotations = action {
            overlayController.clearAll()
            return "{\"status\":\"cleared\"}"
        }
        if case .annotate(let item) = action {
            overlayController.show(item)
            recordTrace(kind: .annotationShown, summary: item.label ?? "Annotation")
            return "{\"status\":\"annotated\"}"
        }

        let geom = latestGeometry
        let inspector = axInspector
        let focused = await Task.detached(priority: .userInitiated) {
            inspector.focusedElement(displayGeometry: geom)
        }.value
        let activeBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let context = SafetyEvaluationContext(
            mode: config.operatingMode,
            dryRun: config.dryRun,
            emergencyStopped: emergencyStopped,
            humanTakeoverActive: humanTakeoverActive,
            targetElement: nil,
            focusedElement: focused,
            activeAppBundleID: activeBundle,
            spokenIntent: intent
        )

        let decision = safetyEngine.evaluate(action: action, context: context)
        recordTrace(kind: .safetyDecision, summary: "FastPath \(decision)")

        switch decision {
        case .block(let reason):
            hudController.viewModel.subtitle = "Blocked: \(reason)"
            return "{\"status\":\"blocked\",\"reason\":\"\(reason)\"}"

        case .downgradeToHighlight(let reason):
            if let pt = action.targetPoint {
                overlayController.show(
                    AnnotationItem(
                        rect: NormalizedRect(x: max(0, pt.x - 28), y: max(0, pt.y - 20), width: 56, height: 40),
                        style: .highlight,
                        label: action.targetHint ?? "Guide Cue",
                        colorHex: "#38BDF8",
                        ttlSeconds: 4.5
                    )
                )
            }
            return "{\"status\":\"highlighted_only\",\"reason\":\"\(reason)\"}"

        case .requireConfirmation(let reason, let category):
            let approved = await requestUserConfirmation(
                summary: action.targetHint ?? "\(action)",
                reason: reason,
                category: category,
                highlightPoint: action.targetPoint
            )
            guard approved else {
                return "{\"status\":\"denied_by_user\"}"
            }
            return await runNativeAction(action, axSnapshot: nil)

        case .allow:
            return await runNativeAction(action, axSnapshot: nil)
        }
    }

    private func runNativeAction(_ action: ControlAction, axSnapshot: AXWindowSnapshot?) async -> String {
        if let pt = action.targetPoint {
            overlayController.show(
                AnnotationItem(
                    rect: NormalizedRect(x: max(0, pt.x - 12), y: max(0, pt.y - 12), width: 24, height: 24),
                    style: .ripple,
                    colorHex: "#F59E0B",
                    ttlSeconds: 1.2
                )
            )
        }
        await interruptCoordinator.setAgentExecuting(true)
        defer {
            Task { await interruptCoordinator.setAgentExecuting(false) }
        }
        do {
            try await inputExecutor.execute(action, displayGeometry: latestGeometry, axSnapshot: axSnapshot)
            await frameRefreshSignal.requestImmediateFrame()
            recordTrace(kind: .actionExecuted, summary: "FastPath executed \(action)")
            return "{\"status\":\"ok\"}"
        } catch {
            appendLog("Action failed: \(error.localizedDescription)")
            return "{\"status\":\"error\",\"message\":\"\(error.localizedDescription)\"}"
        }
    }

    // MARK: - Async Background Worker (M3)

    public func startWorkerTask(goal: String, notifyClient: (any RealtimeSessionProvider)? = nil) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        markVoiceActivity()
        workerTask?.cancel()
        let runID = UUID()
        activeWorkerRunID = runID
        activeErrorBanner = nil
        isWorkerRunning = true
        if !hudVisible { toggleHUD() }
        hudController.viewModel.sessionState = .runningWorkerTask
        hudController.viewModel.subtitle = "Worker: \(trimmed)"
        appendTimeline(
            .action,
            title: resolvedLanguage == .zhHans ? "派发后台任务" : "Worker Task Dispatched",
            detail: "\(trimmed) · \(config.workerProvider.model)"
        )
        appendLog("Dispatched Worker task (\(config.workerProvider.kind.displayName)): \(trimmed)")

        let provider = WorkerProviderFactory.makeProvider(
            config: config.workerProvider,
            credentialStore: credentialStore
        )

        let env = WorkerEnvironment(
            observe: { [weak self] in
                guard let self else {
                    throw SkyVisionError.noDisplayAvailable
                }
                let scope = await MainActor.run { self.config.privacy.captureScope }
                let privacy = await MainActor.run { self.config.privacy }
                let frame = try await self.captureService.captureFrame(scope: scope, privacy: privacy)
                let geometry = frame.metadata.displayGeometry
                await MainActor.run {
                    if self.latestGeometry != geometry {
                        self.latestGeometry = geometry
                        self.overlayController.attach(to: geometry)
                    }
                }
                let ax = self.axInspector.captureFrontmostWindow(displayGeometry: geometry)
                let desktopDigest = await MainActor.run {
                    self.buildLiveDesktopDigest(axSnapshot: ax)
                }
                if let recorder = await MainActor.run(body: { self.traceRecorder }) {
                    let frameFile = try? await recorder.saveFrameSnapshot(frame.jpegData)
                    _ = try? await recorder.record(
                        kind: .screenCaptured,
                        summary: "Worker observation frame",
                        snapshotFileName: frameFile
                    )
                    if let ax {
                        let axFile = try? await recorder.saveAXSnapshot(ax)
                        _ = try? await recorder.record(
                            kind: .axCaptured,
                            summary: "Worker AX: \(ax.appName) (\(ax.totalNodeCount) nodes)",
                            snapshotFileName: axFile
                        )
                    }
                }
                return WorkerSnapshotBundle(
                    screenshotJPEG: frame.jpegData,
                    axSnapshot: ax,
                    displayGeometry: geometry,
                    desktopContext: desktopDigest
                )
            },
            safetyContext: { [weak self] targetElement, intent in
                guard let self else { return SafetyEvaluationContext(mode: .guide) }
                let (mode, dryRun, stopped, takeover, geometry) = await MainActor.run {
                    (
                        self.config.operatingMode,
                        self.config.dryRun,
                        self.emergencyStopped,
                        self.humanTakeoverActive,
                        self.latestGeometry
                    )
                }
                let focused = self.axInspector.focusedElement(displayGeometry: geometry)
                let activeBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                return SafetyEvaluationContext(
                    mode: mode,
                    dryRun: dryRun,
                    emergencyStopped: stopped,
                    humanTakeoverActive: takeover,
                    targetElement: targetElement,
                    focusedElement: focused,
                    activeAppBundleID: activeBundle,
                    spokenIntent: intent
                )
            },
            requestConfirmation: { [weak self] action, reason, category in
                guard let self else { return false }
                return await self.requestUserConfirmation(
                    summary: action.targetHint ?? "\(action)",
                    reason: reason,
                    category: category,
                    highlightPoint: action.targetPoint
                )
            },
            showAnnotation: { [weak self] item in
                await MainActor.run {
                    self?.overlayController.show(item)
                }
            },
            executeAction: { [weak self] action, geometry, axSnapshot in
                guard let self else { return }
                await self.interruptCoordinator.setAgentExecuting(true)
                defer {
                    Task { await self.interruptCoordinator.setAgentExecuting(false) }
                }
                try await self.inputExecutor.execute(action, displayGeometry: geometry, axSnapshot: axSnapshot)
            },
            onProgress: { [weak self] update in
                await MainActor.run {
                    guard let self else { return }
                    self.hudController.viewModel.subtitle = "Worker [\(update.stepIndex)]: \(update.message)"
                    self.appendLog("Worker [\(update.state.rawValue)]: \(update.message)")
                    if update.state == .running && update.stepIndex > 0 {
                        self.appendTimeline(
                            .action,
                            title: self.resolvedLanguage == .zhHans
                                ? "执行步骤 \(update.stepIndex)"
                                : "Step \(update.stepIndex)",
                            detail: update.message
                        )
                    }
                }
            },
            traceRecorder: traceRecorder
        )

        workerTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.workerRunner.runTask(
                goal: trimmed,
                provider: provider,
                maxSteps: 10,
                environment: env
            )
            guard self.activeWorkerRunID == runID else { return }
            self.isWorkerRunning = false
            self.markVoiceActivity()
            let summaryText: String
            let spokenUpdate: String?
            switch outcome {
            case .completed(let summary, let steps):
                summaryText = "Worker completed in \(steps) steps: \(summary)"
                spokenUpdate = summary
                self.activeErrorBanner = nil
                self.appendTimeline(
                    .action,
                    title: self.resolvedLanguage == .zhHans
                        ? "任务完成（\(steps) 步）"
                        : "Worker Completed (\(steps) steps)",
                    detail: summary
                )
                self.hudController.viewModel.subtitle = summary
            case .cancelled(let steps):
                summaryText = "Worker cancelled after \(steps) steps."
                spokenUpdate = nil
                self.appendTimeline(
                    .system,
                    title: self.resolvedLanguage == .zhHans ? "后台任务已取消" : "Worker Cancelled",
                    detail: summaryText
                )
            case .reachedMaxSteps(let steps):
                summaryText = "Worker stopped at max steps (\(steps))."
                spokenUpdate = self.resolvedLanguage == .zhHans
                    ? "已执行 \(steps) 步达到上限，已暂停操作。"
                    : "Reached the \(steps)-step limit and paused."
                self.appendTimeline(
                    .system,
                    title: self.resolvedLanguage == .zhHans ? "已达最大步数上限" : "Worker Reached Max Steps",
                    detail: summaryText
                )
            case .failed(let reason, let steps):
                summaryText = "Worker failed at step \(steps): \(reason)"
                spokenUpdate = self.resolvedLanguage == .zhHans
                    ? "执行遇到问题：\(reason)"
                    : "Task failed: \(reason)"
                self.activeErrorBanner = reason
                self.appendTimeline(
                    .error,
                    title: self.resolvedLanguage == .zhHans
                        ? "后台任务失败（第 \(steps) 步）"
                        : "Worker Failed (Step \(steps))",
                    detail: reason
                )
                self.hudController.viewModel.subtitle = reason
            }
            self.audioPipeline.flushPlayback()
            self.pendingAITranscript = ""
            self.suppressLiveModelOutput = false
            self.appendLog(summaryText)
            if self.isLiveSessionActive {
                self.hudController.viewModel.sessionState = .listening
                if let spokenUpdate, !spokenUpdate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try? await notifyClient?.speakAssistantText(spokenUpdate)
                }
            } else if !self.emergencyStopped && !self.humanTakeoverActive {
                self.hudController.viewModel.sessionState = .idle
            }
            self.refreshTraceSessions()
        }
    }

    public func cancelWorkerTask() {
        suppressLiveModelOutput = false
        Task { await workerRunner.cancel() }
        workerTask?.cancel()
        workerTask = nil
        isWorkerRunning = false
        resolveConfirmation(approved: false)
        appendLog("Worker task cancelled.")
    }

    // MARK: - Confirmation Gate (Voice + HUD Button)

    private func requestUserConfirmation(
        summary: String,
        reason: String,
        category: HighRiskCategory,
        highlightPoint: NormalizedPoint?
    ) async -> Bool {
        if !hudVisible { toggleHUD() }
        if let pt = highlightPoint {
            overlayController.show(
                AnnotationItem(
                    rect: NormalizedRect(x: max(0, pt.x - 32), y: max(0, pt.y - 22), width: 64, height: 44),
                    style: .highlight,
                    label: "Confirm: \(summary)",
                    colorHex: "#F59E0B",
                    ttlSeconds: 20.0
                )
            )
        }
        hudController.viewModel.sessionState = .awaitingConfirmation
        hudController.viewModel.subtitle = "Confirm: \(summary)?"
        hudController.viewModel.pendingConfirmation = PendingConfirmationPrompt(
            summary: summary,
            reason: reason,
            category: category
        )
        return await withCheckedContinuation { continuation in
            self.confirmationContinuation?.resume(returning: false)
            self.confirmationContinuation = continuation
        }
    }

    public func resolveConfirmation(approved: Bool) {
        guard let continuation = confirmationContinuation else {
            // Also clear demo prompt if triggered standalone.
            if let demoPrompt = hudController.viewModel.pendingConfirmation {
                hudController.viewModel.pendingConfirmation = nil
                hudController.viewModel.sessionState = isLiveSessionActive ? .listening : .idle
                hudController.viewModel.subtitle = approved ? "Approved: \(demoPrompt.summary)" : "Cancelled: \(demoPrompt.summary)"
                overlayController.clearAll()
            }
            return
        }
        confirmationContinuation = nil
        let summary = hudController.viewModel.pendingConfirmation?.summary ?? "Action"
        hudController.viewModel.pendingConfirmation = nil
        hudController.viewModel.sessionState = isLiveSessionActive ? .listening : .idle
        hudController.viewModel.subtitle = approved ? "Approved: \(summary)" : "Cancelled: \(summary)"
        overlayController.clearAll()
        appendLog("Confirmation \(approved ? "APPROVED" : "DENIED"): \(summary)")
        continuation.resume(returning: approved)
    }

    // MARK: - Permissions

    public func refreshPermissions() {
        screenRecordingGranted = ScreenCaptureService.hasPermission()
        accessibilityGranted = AccessibilityInspector.hasPermission(prompt: false)
        microphoneGranted = VoiceAudioPipeline.hasMicrophonePermission()
    }

    public func requestScreenRecordingPermission() {
        _ = ScreenCaptureService.requestPermission()
        refreshPermissions()
        appendLog("Requested Screen Recording permission.")
    }

    public func requestAccessibilityPermission() {
        _ = AccessibilityInspector.hasPermission(prompt: true)
        refreshPermissions()
        appendLog("Requested Accessibility permission.")
    }

    public func requestMicrophonePermission() {
        Task {
            let granted = await VoiceAudioPipeline.requestMicrophonePermission()
            self.microphoneGranted = granted
            self.appendLog("Microphone permission: \(granted ? "granted" : "denied")")
        }
    }

    // MARK: - HUD & Mode Controls

    public func toggleHUD() {
        hudVisible.toggle()
        if hudVisible {
            hudController.show()
        } else {
            hudController.hide()
        }
    }

    public func toggleOperatingMode() {
        config.operatingMode = (config.operatingMode == .guide) ? .act : .guide
        hudController.viewModel.operatingMode = config.operatingMode
        hudController.viewModel.subtitle = "Mode -> \(config.operatingMode == .guide ? "Guide (visual only)" : "Act")"
        appendLog("Operating mode -> \(config.operatingMode.rawValue)")
    }

    public func setDryRun(_ enabled: Bool) {
        config.dryRun = enabled
        hudController.viewModel.dryRun = enabled
        appendLog("Dry-Run -> \(enabled ? "ON" : "OFF")")
    }

    public func clearStopFlags() {
        emergencyStopped = false
        humanTakeoverActive = false
        hudController.viewModel.sessionState = isLiveSessionActive ? .listening : .idle
        hudController.viewModel.subtitle = t(.hudClearLocksReady)
        appendLog("Cleared emergency stop / takeover locks.")
    }

    public func triggerEmergencyStop(source: String) {
        emergencyStopped = true
        audioPipeline.flushPlayback()
        cancelWorkerTask()
        overlayController.clearAll()
        hudController.viewModel.pendingConfirmation = nil
        hudController.viewModel.sessionState = .emergencyStopped
        hudController.viewModel.subtitle = "\(t(.hudStoppedPrefix)) (\(source))"
        appendLog("EMERGENCY STOP triggered by \(source)")
        recordTrace(kind: .emergencyStop, summary: "Triggered by \(source)")
    }

    private func triggerHumanTakeover() {
        humanTakeoverActive = true
        cancelWorkerTask()
        hudController.viewModel.sessionState = .pausedByTakeover
        hudController.viewModel.subtitle = t(.hudPausedTakeover)
        appendLog("Human mouse takeover detected; yielded control.")
        recordTrace(kind: .humanTakeover, summary: "Mouse moved by user during execution")
    }

    // MARK: - M1/M3 Native Self-Test Demos

    public func runOverlayDemo() {
        overlayController.attach(to: latestGeometry)
        overlayController.show(
            AnnotationItem(
                rect: NormalizedRect(x: 360, y: 260, width: 280, height: 140),
                style: .highlight,
                label: t(.diagOverlayLabel),
                colorHex: "#38BDF8",
                ttlSeconds: 4.5
            )
        )
        overlayController.show(
            AnnotationItem(
                rect: NormalizedRect(x: 480, y: 310, width: 40, height: 40),
                style: .arrow(from: NormalizedPoint(x: 240, y: 180)),
                label: t(.diagArrowLabel),
                colorHex: "#22D3EE",
                ttlSeconds: 4.5
            )
        )
        appendTimeline(.annotation, title: t(.diagOverlay), detail: t(.diagOverlayLabel))
        appendLog("Rendered click-through overlay demo.")
        recordTrace(kind: .annotationShown, summary: "Rendered overlay demo")
        refreshTraceSessions()
    }

    public func runScreenCaptureDemo() {
        Task {
            let started = Date()
            do {
                let frame = try await captureService.captureFrame(
                    scope: config.privacy.captureScope,
                    privacy: config.privacy
                )
                let latencyMs = Int(Date().timeIntervalSince(started) * 1000)
                let geom = frame.metadata.displayGeometry
                latestGeometry = geom
                lastCaptureSummary = "\(geom.pixelWidth)x\(geom.pixelHeight) • \(frame.metadata.byteCount / 1024) KB • \(latencyMs)ms • excluded \(frame.metadata.excludedBundleIDs.count) apps"
                appendTimeline(.action, title: t(.diagCapture), detail: lastCaptureSummary, latencyMs: latencyMs)
                appendLog("Screen captured: \(lastCaptureSummary)")
                if let recorder = traceRecorder {
                    let fileName = try? await recorder.saveFrameSnapshot(frame.jpegData)
                    _ = try? await recorder.record(
                        kind: .screenCaptured,
                        summary: lastCaptureSummary,
                        latencyMs: latencyMs,
                        snapshotFileName: fileName
                    )
                }
                refreshTraceSessions()
            } catch {
                activeErrorBanner = error.localizedDescription
                lastCaptureSummary = "Error: \(error.localizedDescription)"
                appendTimeline(.error, title: t(.diagCapture), detail: error.localizedDescription)
                appendLog("Capture failed: \(error.localizedDescription)")
            }
        }
    }

    public func runAXInspectionDemo() {
        let geom = latestGeometry
        let inspector = axInspector
        Task { [weak self] in
            let started = Date()
            let snapshot = await Task.detached(priority: .userInitiated) {
                inspector.captureFrontmostWindow(displayGeometry: geom)
            }.value
            guard let self else { return }
            guard let snapshot else {
                self.lastAXSummary = self.resolvedLanguage == .zhHans
                    ? "需要授予辅助功能权限或存在前台窗口。"
                    : "Accessibility permission required or no frontmost window."
                self.activeErrorBanner = self.lastAXSummary
                self.appendTimeline(.error, title: self.t(.diagAX), detail: self.lastAXSummary)
                self.appendLog(self.lastAXSummary)
                return
            }
            let latencyMs = Int(Date().timeIntervalSince(started) * 1000)
            let summary = "\(snapshot.appName) — \"\(snapshot.windowTitle ?? "Untitled")\" • \(snapshot.totalNodeCount) AX nodes • \(latencyMs)ms"
            self.lastAXSummary = summary
            self.appendTimeline(.action, title: self.t(.diagAX), detail: summary, latencyMs: latencyMs)
            self.appendLog("AX captured: \(summary)")
            if let recorder = self.traceRecorder {
                let fileName = try? await recorder.saveAXSnapshot(snapshot)
                _ = try? await recorder.record(
                    kind: .axCaptured,
                    summary: summary,
                    latencyMs: latencyMs,
                    snapshotFileName: fileName
                )
                self.refreshTraceSessions()
            }
        }
    }

    public func runHighRiskGateDemo() {
        Task {
            appendTimeline(.safety, title: t(.diagHighRisk), detail: "Click \"Send Email\"")
            let approved = await requestUserConfirmation(
                summary: "Click \"Send Email\"",
                reason: resolvedLanguage == .zhHans
                    ? "该操作将发送外部邮件或消息，需要你的明确确认。"
                    : "Action appears to send a message or email.",
                category: .messaging,
                highlightPoint: NormalizedPoint(x: 780, y: 820)
            )
            appendTimeline(
                .safety,
                title: approved
                    ? (resolvedLanguage == .zhHans ? "高危操作已放行" : "High-risk action approved")
                    : (resolvedLanguage == .zhHans ? "高危操作已取消" : "High-risk action cancelled"),
                detail: "Click \"Send Email\""
            )
            appendLog("High-risk demo gate returned: \(approved ? "APPROVED" : "DENIED")")
        }
    }

    // MARK: - Trace Inspector (M4)

    public func refreshTraceSessions() {
        traceSessions = TraceLoader.listSessions(in: TraceRecorder.defaultBaseDirectory())
        if let selected = selectedTraceDirectory {
            loadTraceEvents(from: selected)
        }
    }

    public func loadTraceEvents(from directory: URL) {
        selectedTraceDirectory = directory
        selectedTraceEvents = (try? TraceLoader.loadEvents(from: directory)) ?? []
    }

    // MARK: - Credentials & Provider Presets

    public func applyDoubaoFullStackPreset() {
        config.liveProvider = ProviderEndpointConfig(
            kind: .doubao,
            baseURL: ProviderEndpointConfig.defaultDoubaoRealtimeURL,
            model: DoubaoBinaryProtocol.defaultResourceID,
            appID: config.liveProvider.appID,
            speaker: config.liveProvider.speaker ?? ProviderEndpointConfig.defaultDoubaoSpeaker
        )
        config.workerProvider = ProviderEndpointConfig(
            kind: .doubao,
            baseURL: ProviderEndpointConfig.defaultDoubaoArkBaseURL,
            model: ProviderEndpointConfig.defaultDoubaoArkModel
        )
        appendTimeline(
            .system,
            title: resolvedLanguage == .zhHans ? "已切换至豆包全链路（国内直连）" : "Switched to Doubao Full Stack",
            detail: "Live: volc.speech.dialog · Worker: \(config.workerProvider.model)"
        )
    }

    public func applyGeminiFullStackPreset() {
        config.liveProvider = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-4-live"
        )
        config.workerProvider = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-3.5-flash-lite"
        )
        appendTimeline(
            .system,
            title: resolvedLanguage == .zhHans ? "已切换至 Gemini 全链路（快速版）" : "Switched to Gemini Full Stack",
            detail: "Live: gemini-4-live · Worker: gemini-3.5-flash-lite"
        )
    }

    public func applyHybridPreset() {
        config.liveProvider = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-4-live"
        )
        config.workerProvider = ProviderEndpointConfig(
            kind: .doubao,
            baseURL: ProviderEndpointConfig.defaultDoubaoArkBaseURL,
            model: ProviderEndpointConfig.defaultDoubaoArkModel
        )
        appendTimeline(
            .system,
            title: resolvedLanguage == .zhHans ? "已切换至 Gemini 语音 + 豆包视觉" : "Switched to Gemini Live + Doubao Vision",
            detail: "Live: gemini-4-live · Worker: \(config.workerProvider.model)"
        )
    }

    public func hasAPIKey(for provider: ProviderKind) -> Bool {
        credentialStore.apiKey(for: provider) != nil
    }

    public func discoverWorkerModels() {
        guard !isDiscoveringModels else { return }
        isDiscoveringModels = true
        modelDiscoveryHint = nil
        let workerCfg = config.workerProvider
        let creds = credentialStore
        Task { [weak self] in
            guard let self else { return }
            do {
                let models = try await WorkerProviderFactory.discoverAvailableModels(
                    config: workerCfg,
                    credentialStore: creds
                )
                self.discoveredWorkerModels = Array(models.prefix(16))
                if models.isEmpty {
                    self.modelDiscoveryHint = self.resolvedLanguage == .zhHans
                        ? "接口未返回模型列表，请直接从控制台「在线推理」复制接入点 ID (ep-xxxx) 填入上方输入框。"
                        : "No models returned by /models; paste your Endpoint ID (ep-xxxx) or model ID directly."
                } else {
                    self.modelDiscoveryHint = self.resolvedLanguage == .zhHans
                        ? "检测到 \(models.count) 个可用模型/接入点，点击下方标签即可一键选用："
                        : "Found \(models.count) models; click a chip to select:"
                }
            } catch {
                self.discoveredWorkerModels = []
                self.modelDiscoveryHint = error.localizedDescription
            }
            self.isDiscoveringModels = false
        }
    }

    public func saveAPIKey(_ key: String, for provider: ProviderKind) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try credentialStore.deleteAPIKey(for: provider)
                appendLog("Removed \(provider.displayName) key from Keychain.")
            } else {
                try credentialStore.saveAPIKey(trimmed, for: provider)
                appendLog("Saved \(provider.displayName) key to Keychain.")
            }
            objectWillChange.send()
        } catch {
            appendLog("Keychain error: \(error.localizedDescription)")
        }
    }

    public func hasDoubaoSpeechToken() -> Bool {
        credentialStore.secret(
            forAccount: CredentialAccount.doubaoSpeechAccessToken,
            envVar: CredentialAccount.doubaoSpeechEnvVar
        ) != nil
    }

    public func saveDoubaoSpeechToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try credentialStore.deleteSecret(forAccount: CredentialAccount.doubaoSpeechAccessToken)
                appendLog("Removed Doubao Speech access token from Keychain.")
            } else {
                try credentialStore.saveSecret(trimmed, forAccount: CredentialAccount.doubaoSpeechAccessToken)
                appendLog("Saved Doubao Speech access token to Keychain.")
            }
            objectWillChange.send()
        } catch {
            appendLog("Keychain error: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func recordTrace(kind: TraceEventKind, summary: String) {
        guard let recorder = traceRecorder else { return }
        Task {
            _ = try? await recorder.record(kind: kind, summary: summary)
        }
    }

    private func flushTranscriptBuffers(userOnly: Bool) {
        let userText = pendingUserTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userText.isEmpty {
            pendingUserTranscript = ""
            appendTimeline(.voice, title: userText, detail: resolvedLanguage == .zhHans ? "你的语音" : "You")
            recordTrace(kind: .transcript, summary: "User: \(userText)")
        }
        guard !userOnly else { return }
        let aiText = pendingAITranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !aiText.isEmpty {
            pendingAITranscript = ""
            appendTimeline(.voice, title: aiText, detail: "SkyHarness")
            recordTrace(kind: .transcript, summary: "AI: \(aiText)")
        }
    }

    public func appendTimeline(
        _ kind: TimelineEntryKind,
        title: String,
        detail: String? = nil,
        latencyMs: Int? = nil
    ) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let entry = TimelineEntry(
            timeLabel: formatter.string(from: Date()),
            kind: kind,
            title: title,
            detail: detail,
            latencyMs: latencyMs
        )
        timeline.insert(entry, at: 0)
        if timeline.count > 60 {
            timeline.removeLast(timeline.count - 60)
        }
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        statusLog.insert("[\(formatter.string(from: Date()))] \(message)", at: 0)
        if statusLog.count > 80 {
            statusLog.removeLast(statusLog.count - 80)
        }
    }
}
