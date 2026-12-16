import CoreGraphics
import Foundation
import SkyControl
import SkyCore
import SkyLive
import SkyTrace
import SkyVision
import SkyWorker
import Testing

// MARK: - Test Double for Async Worker Loop

private actor ScriptedWorkerProvider: WorkerModelProvider {
    nonisolated let endpoint = ProviderEndpointConfig(kind: .gemini, baseURL: nil, model: "scripted-mock")
    private var steps: [WorkerStepResult]
    private(set) var receivedObservations: [WorkerObservation] = []

    init(steps: [WorkerStepResult]) {
        self.steps = steps
    }

    func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        receivedObservations.append(observation)
        guard !steps.isEmpty else {
            return WorkerStepResult(thought: "Done", isCompleted: true, summary: "Finished")
        }
        return steps.removeFirst()
    }
}

private actor ActionRecorder {
    private(set) var executed: [ControlAction] = []
    private(set) var annotations: [AnnotationItem] = []

    func recordExecution(_ action: ControlAction) {
        executed.append(action)
    }

    func recordAnnotation(_ item: AnnotationItem) {
        annotations.append(item)
    }
}

@Suite("SkyHarness M1–M4 Core, Live & Worker Tests")
struct SkyHarnessTests {
    // MARK: - Coordinate Mapping

    @Test("CoordinateMapper handles multi-display negative origin and round-trips accurately")
    func coordinateRoundTrip() {
        let secondaryDisplay = DisplayGeometry(
            displayID: 2,
            globalFrame: ScreenRect(x: -1920, y: 120, width: 1920, height: 1080),
            scaleFactor: 2.0
        )
        let norm = NormalizedPoint(x: 250, y: 500)
        let global = CoordinateMapper.normalizedToGlobalCGPoint(norm, in: secondaryDisplay)
        #expect(abs(global.x - (-1440.0)) < 0.001)
        #expect(abs(global.y - 660.0) < 0.001)

        let back = CoordinateMapper.globalCGPointToNormalized(global, in: secondaryDisplay)
        #expect(abs(back.x - 250.0) < 0.001)
        #expect(abs(back.y - 500.0) < 0.001)
    }

    @Test("NormalizedPoint and NormalizedRect clamp out-of-bounds values")
    func normalizedClamping() {
        let pt = NormalizedPoint(x: -50, y: 1400)
        #expect(pt.x == 0)
        #expect(pt.y == 1000)

        let rect = NormalizedRect(x: 900, y: 800, width: 300, height: 400)
        #expect(rect.width == 100)
        #expect(rect.height == 200)
    }

    // MARK: - Safety Policy Engine

    @Test("Guide mode downgrades mutating clicks to visual highlights while allowing annotations")
    func guideModeSafety() {
        let engine = SafetyPolicyEngine()
        let guideContext = SafetyEvaluationContext(mode: .guide)

        let clickDecision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 500, y: 500), targetHint: "OK"),
            context: guideContext
        )
        if case .downgradeToHighlight = clickDecision {
            // Expected
        } else {
            Issue.record("Expected downgradeToHighlight in guide mode, got \(clickDecision)")
        }

        let annotateDecision = engine.evaluate(
            action: .annotate(AnnotationItem(rect: NormalizedRect(x: 100, y: 100, width: 50, height: 50))),
            context: guideContext
        )
        #expect(annotateDecision == .allow)
    }

    @Test("AXSecureTextField password inputs and protected apps are strictly blocked")
    func secureFieldHardBlock() {
        let engine = SafetyPolicyEngine()
        let passwordNode = AXElementNode(
            id: "ax-9",
            role: "AXSecureTextField",
            title: "Password",
            isSecureTextField: true
        )

        let typeDecision = engine.evaluate(
            action: .typeText(text: "secret", useClipboard: true),
            context: SafetyEvaluationContext(mode: .act, focusedElement: passwordNode)
        )
        if case .block = typeDecision {
            // Expected
        } else {
            Issue.record("Expected hard block on AXSecureTextField, got \(typeDecision)")
        }

        let appDecision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 300, y: 300)),
            context: SafetyEvaluationContext(mode: .act, activeAppBundleID: "com.1password.1password")
        )
        if case .block = appDecision {
            // Expected
        } else {
            Issue.record("Expected hard block inside 1Password, got \(appDecision)")
        }
    }

    @Test("High-risk actions require user confirmation in English and Chinese")
    func highRiskConfirmationGate() {
        let engine = SafetyPolicyEngine()
        let ctx = SafetyEvaluationContext(mode: .act)

        let sendDecision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 700, y: 800), targetHint: "Send Email"),
            context: ctx
        )
        if case .requireConfirmation(_, let category) = sendDecision {
            #expect(category == .messaging)
        } else {
            Issue.record("Expected messaging confirmation, got \(sendDecision)")
        }

        let payDecision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 700, y: 800), targetHint: "立即支付"),
            context: ctx
        )
        if case .requireConfirmation(_, let category) = payDecision {
            #expect(category == .paymentOrPurchase)
        } else {
            Issue.record("Expected payment confirmation, got \(payDecision)")
        }

        let cmdDeleteDecision = engine.evaluate(
            action: .keyCombo(key: "delete", modifiers: [.command]),
            context: ctx
        )
        if case .requireConfirmation(_, let category) = cmdDeleteDecision {
            #expect(category == .destructiveFileAction)
        } else {
            Issue.record("Expected destructive confirmation for Cmd+Delete, got \(cmdDeleteDecision)")
        }

        let benignDecision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 200, y: 200), targetHint: "Next Page"),
            context: ctx
        )
        #expect(benignDecision == .allow)
    }

    @Test("Dry-run downgrades otherwise allowed actions without executing")
    func dryRunDowngrade() {
        let engine = SafetyPolicyEngine()
        let decision = engine.evaluate(
            action: .click(point: NormalizedPoint(x: 100, y: 100), targetHint: "Search"),
            context: SafetyEvaluationContext(mode: .act, dryRun: true)
        )
        if case .downgradeToHighlight = decision {
            // Expected
        } else {
            Issue.record("Expected dry-run downgrade, got \(decision)")
        }
    }

    // MARK: - Interrupt & Human Takeover Detectors

    @Test("DoubleEscapeDetector triggers only when two presses occur within threshold")
    func doubleEscapeDetection() {
        var detector = DoubleEscapeDetector(intervalMs: 450)
        #expect(detector.registerEscapePress(at: 10.0) == false)
        #expect(detector.registerEscapePress(at: 10.8) == false)
        #expect(detector.registerEscapePress(at: 11.1) == true)
        #expect(detector.registerEscapePress(at: 11.2) == false)
    }

    @Test("PhysicalTakeoverDetector ignores synthetic moves and catches human grab")
    func physicalMouseTakeover() {
        var detector = PhysicalTakeoverDetector(movementThresholdPt: 48.0, syntheticGraceWindowSeconds: 0.14)
        detector.recordSyntheticMove(to: CGPoint(x: 500, y: 500), at: 100.0)

        #expect(detector.observePointerMove(to: CGPoint(x: 502, y: 501), at: 100.05, isAgentExecuting: true) == false)
        #expect(detector.observePointerMove(to: CGPoint(x: 620, y: 500), at: 100.25, isAgentExecuting: true) == true)
        #expect(detector.observePointerMove(to: CGPoint(x: 900, y: 900), at: 101.0, isAgentExecuting: false) == false)
    }

    // MARK: - Gemini Live Protocol & Fast Path Tool Dispatcher (M2)

    @Test("GeminiLiveClient parses audio chunks, transcripts, interrupts, and tool calls")
    func geminiLiveMessageParsing() throws {
        let samplePCM = Data([0x01, 0x02, 0x03, 0x04]).base64EncodedString()
        let json = """
        {
          "serverContent": {
            "interrupted": true,
            "inputTranscription": { "text": "帮我点左上角", "finished": true },
            "outputTranscription": { "text": "好的，正在高亮", "finished": false },
            "modelTurn": {
              "parts": [
                { "inlineData": { "mimeType": "audio/pcm;rate=24000", "data": "\(samplePCM)" } }
              ]
            }
          },
          "toolCall": {
            "functionCalls": [
              {
                "id": "call-42",
                "name": "highlight_region",
                "args": { "x": 100, "y": 200, "width": 80, "height": 40, "label": "Settings" }
              }
            ]
          }
        }
        """
        let events = GeminiLiveClient.parseServerMessage(Data(json.utf8))
        #expect(events.count == 5)

        var sawInterrupt = false
        var sawAudio = false
        var sawToolCall: RealtimeToolCall?
        for event in events {
            switch event {
            case .interrupted: sawInterrupt = true
            case .audioOutputPCM(let data): sawAudio = (data == Data([0x01, 0x02, 0x03, 0x04]))
            case .toolCallRequested(let call): sawToolCall = call
            default: break
            }
        }
        #expect(sawInterrupt)
        #expect(sawAudio)
        #expect(sawToolCall?.id == "call-42")

        let dispatched = try FastPathToolDispatcher.parse(sawToolCall!)
        if case .controlAction(.annotate(let item)) = dispatched {
            #expect(item.label == "Settings")
            #expect(item.rect.x == 100)
            #expect(item.rect.y == 200)
        } else {
            Issue.record("Expected annotate command, got \(dispatched)")
        }
    }

    @Test("FastPathToolDispatcher parses click, dispatch_task, steer_task, and voice confirmation")
    func fastPathDispatcherCoverage() throws {
        let dispatchCall = RealtimeToolCall(id: "1", name: "dispatch_task", argumentsJSON: #"{"goal":"Book flight"}"#)
        #expect(try FastPathToolDispatcher.parse(dispatchCall) == .dispatchTask(goal: "Book flight"))

        let steerCall = RealtimeToolCall(id: "2", name: "steer_task", argumentsJSON: #"{"instruction":"Use Wednesday"}"#)
        #expect(try FastPathToolDispatcher.parse(steerCall) == .steerTask(instruction: "Use Wednesday"))

        let confirmCall = RealtimeToolCall(id: "3", name: "confirm_pending_action", argumentsJSON: #"{"approved":true}"#)
        #expect(try FastPathToolDispatcher.parse(confirmCall) == .confirmPendingAction(approved: true))

        let keyCall = RealtimeToolCall(id: "4", name: "key_combo", argumentsJSON: #"{"key":"c","modifiers":["command"]}"#)
        #expect(try FastPathToolDispatcher.parse(keyCall) == .controlAction(.keyCombo(key: "c", modifiers: [.command])))
    }

    // MARK: - Async Worker Loop, Steering & Confirmation Gate (M3)

    @Test("WorkerTaskRunner executes multi-step workflow, honors high-risk gate, and drains steering notes")
    func workerTaskRunnerEndToEnd() async {
        let runner = WorkerTaskRunner()
        let recorder = ActionRecorder()
        let provider = ScriptedWorkerProvider(steps: [
            WorkerStepResult(
                thought: "Click search field",
                action: .click(point: NormalizedPoint(x: 400, y: 120), targetHint: "Search Bar"),
                isCompleted: false
            ),
            WorkerStepResult(
                thought: "Click Send button",
                action: .click(point: NormalizedPoint(x: 820, y: 760), targetHint: "Send Email"),
                isCompleted: false
            ),
            WorkerStepResult(
                thought: "Email sent",
                isCompleted: true,
                summary: "Sent email successfully"
            ),
        ])

        let geom = DisplayGeometry(displayID: 1, globalFrame: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
        let env = WorkerEnvironment(
            observe: {
                WorkerSnapshotBundle(screenshotJPEG: nil, axSnapshot: nil, displayGeometry: geom)
            },
            safetyContext: { target, intent in
                SafetyEvaluationContext(mode: .act, targetElement: target, spokenIntent: intent)
            },
            requestConfirmation: { action, _, category in
                // Inject a mid-flight steering note right when confirming step 2!
                await runner.steer("CC Alex as well")
                return category == .messaging && action.targetHint == "Send Email"
            },
            showAnnotation: { item in
                await recorder.recordAnnotation(item)
            },
            executeAction: { action, _, _ in
                await recorder.recordExecution(action)
            },
            onProgress: { _ in }
        )

        let outcome = await runner.runTask(goal: "Search and send email", provider: provider, maxSteps: 5, environment: env)
        #expect(outcome == .completed(summary: "Sent email successfully", stepsExecuted: 2))

        let executed = await recorder.executed
        #expect(executed.count == 2)

        let observations = await provider.receivedObservations
        #expect(observations.count == 3)
        #expect(observations[2].steeringNotes == ["CC Alex as well"])
    }

    // MARK: - Trace Recorder & Loader (M4)

    @Test("TraceRecorder persists JSONL events and snapshots and reloads cleanly")
    func tracePersistenceRoundTrip() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("skyharness-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let recorder = try TraceRecorder(baseDirectory: tempBase, sessionID: "test-session")
        let jpegFile = try await recorder.saveFrameSnapshot(Data([0xFF, 0xD8, 0xFF, 0xD9]))
        _ = try await recorder.record(kind: .sessionStarted, summary: "Start")
        _ = try await recorder.record(
            kind: .screenCaptured,
            summary: "Captured display",
            latencyMs: 42,
            snapshotFileName: jpegFile
        )

        let sessions = TraceLoader.listSessions(in: tempBase)
        #expect(sessions.count == 1)
        #expect(sessions.first?.eventCount == 2)

        let events = try TraceLoader.loadEvents(from: recorder.sessionDirectory)
        #expect(events.count == 2)
        #expect(events[1].latencyMs == 42)
        #expect(events[1].snapshotFileName == jpegFile)
    }

    // MARK: - Worker Response Parser & Prompt Security

    @Test("WorkerResponseParser unwraps markdown JSON fences and parses ControlAction")
    func workerJSONParsing() throws {
        let raw = """
        ```json
        {
          "thought": "Click the Compose button",
          "isCompleted": false,
          "summary": null,
          "action": {
            "clickElement": {
              "elementID": "ax-4",
              "fallbackPoint": { "x": 120, "y": 240 },
              "targetHint": "Compose"
            }
          }
        }
        ```
        """
        let step = try WorkerResponseParser.parseStep(from: raw, latencyMs: 310)
        #expect(step.thought == "Click the Compose button")
        #expect(step.isCompleted == false)
        #expect(step.latencyMs == 310)
        #expect(
            step.action == .clickElement(
                elementID: "ax-4",
                fallbackPoint: NormalizedPoint(x: 120, y: 240),
                targetHint: "Compose"
            )
        )
    }

    @Test("Worker prompt excludes AXSecureTextField nodes")
    func workerPromptFiltersSecureFields() {
        let root = AXElementNode(
            id: "ax-0",
            role: "AXWindow",
            title: "Login",
            frame: NormalizedRect.full,
            children: [
                AXElementNode(
                    id: "ax-1",
                    role: "AXTextField",
                    title: "Username",
                    frame: NormalizedRect(x: 100, y: 100, width: 200, height: 30)
                ),
                AXElementNode(
                    id: "ax-2",
                    role: "AXSecureTextField",
                    title: "Master Secret",
                    frame: NormalizedRect(x: 100, y: 150, width: 200, height: 30),
                    isSecureTextField: true
                ),
            ]
        )
        let snapshot = AXWindowSnapshot(appName: "Browser", processID: 123, windowTitle: "Login", root: root, totalNodeCount: 3)
        let obs = WorkerObservation(
            goal: "Sign in",
            stepIndex: 1,
            screenshotJPEG: nil,
            displayGeometry: DisplayGeometry(displayID: 1, globalFrame: ScreenRect(x: 0, y: 0, width: 1440, height: 900)),
            axSnapshot: snapshot
        )
        let prompt = WorkerResponseParser.buildUserPrompt(for: obs)
        #expect(prompt.contains("Username"))
        #expect(!prompt.contains("Master Secret"))
    }

    // MARK: - Stability & UX Optimizations (Config, Frame Diff, Reconnect, Multi-Display)

    @Test("CoordinateMapper converts Quartz top-left rects to AppKit bottom-left across displays")
    func quartzToAppKitMultiDisplay() {
        let primaryH = 900.0
        let primary = CoordinateMapper.globalQuartzRectToAppKitRect(
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            primaryDisplayHeight: primaryH
        )
        #expect(primary == CGRect(x: 0, y: 0, width: 1440, height: 900))

        // Secondary display positioned directly ABOVE primary (Quartz y = -1080)
        let above = CoordinateMapper.globalQuartzRectToAppKitRect(
            CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            primaryDisplayHeight: primaryH
        )
        #expect(above == CGRect(x: 0, y: 900, width: 1920, height: 1080))

        // Secondary display positioned BELOW primary (Quartz y = 900)
        let below = CoordinateMapper.globalQuartzRectToAppKitRect(
            CGRect(x: -200, y: 900, width: 1920, height: 1080),
            primaryDisplayHeight: primaryH
        )
        #expect(below == CGRect(x: -200, y: -1080, width: 1920, height: 1080))
    }

    @Test("ConfigurationStore persists non-secret settings and resets cleanly")
    func configurationPersistenceRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skyharness-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ConfigurationStore(fileURL: tempDir.appendingPathComponent("config.json"))
        var cfg = SkyConfiguration()
        cfg.operatingMode = .act
        cfg.audioMonitoringMode = .headset
        cfg.frameDiffThreshold = 11.0
        cfg.idleHeartbeatSeconds = 7.0
        cfg.workerProvider = ProviderEndpointConfig(kind: .anthropic, baseURL: "https://proxy.example.com", model: "claude-sonnet-4-20250514")

        try store.save(cfg)
        let loaded = store.load()
        #expect(loaded == cfg)

        try store.reset()
        #expect(store.load() == SkyConfiguration())
    }

    @Test("AdaptiveFrameFilter skips static frames, emits on motion, heartbeat, or forceRefresh")
    func adaptiveFrameFilterBehavior() {
        var filter = AdaptiveFrameFilter(changeThreshold: 6.0, idleHeartbeatSeconds: 5.0)
        let flat100 = [UInt8](repeating: 100, count: 256)
        let flat102 = [UInt8](repeating: 102, count: 256) // MAD = 2 < 6
        let flat130 = [UInt8](repeating: 130, count: 256) // MAD = 30 >= 6

        #expect(filter.evaluate(fingerprint: flat100, at: 10.0).reason == .initial)
        #expect(filter.evaluate(fingerprint: flat102, at: 11.0).shouldEmit == false)
        #expect(filter.evaluate(fingerprint: flat102, at: 12.0, forceRefresh: true).reason == .forcedRefresh)
        #expect(filter.evaluate(fingerprint: flat102, at: 14.0).shouldEmit == false)
        #expect(filter.evaluate(fingerprint: flat102, at: 17.5).reason == .idleHeartbeat)
        #expect(filter.evaluate(fingerprint: flat130, at: 18.0).reason == .motionDetected)
    }

    @Test("ReconnectBackoffPolicy computes exponential delays and rejects auth failures")
    func reconnectBackoffAndSessionResumptionParsing() {
        let policy = ReconnectBackoffPolicy(maxAttempts: 5, baseDelaySeconds: 1.0, maxDelaySeconds: 16.0)
        #expect(policy.delay(forAttempt: 1) == 1.0)
        #expect(policy.delay(forAttempt: 2) == 2.0)
        #expect(policy.delay(forAttempt: 5) == 16.0)
        #expect(policy.delay(forAttempt: 6) == nil)
        #expect(ReconnectBackoffPolicy.isNonRetryableError("HTTP 403 Forbidden: API_KEY_INVALID") == true)
        #expect(ReconnectBackoffPolicy.isNonRetryableError("The network connection was lost") == false)

        let msg = """
        {
          "sessionResumptionUpdate": { "newHandle": "resume-xyz-99", "resumable": true },
          "goAway": { "timeLeft": "30s" }
        }
        """
        let events = GeminiLiveClient.parseServerMessage(Data(msg.utf8))
        #expect(events.count == 2)
        var handleFound: String?
        var goAwaySec: Double?
        for e in events {
            if case .sessionResumptionHandleUpdated(let h) = e { handleFound = h }
            if case .serverGoAway(let s) = e { goAwaySec = s }
        }
        #expect(handleFound == "resume-xyz-99")
        #expect(goAwaySec == 30.0)
    }

    @Test("AppLanguage resolves system locales, L10n renders zh-Hans/en, and old config JSON decodes cleanly")
    func localizationAndBackwardCompatibleConfig() throws {
        #expect(AppLanguage.system.resolved(preferredLanguages: ["zh-Hans-CN", "en-US"]) == .zhHans)
        #expect(AppLanguage.system.resolved(preferredLanguages: ["en-US"]) == .en)
        #expect(L10n.text(.modeGuide, language: .zhHans) == "引导模式")
        #expect(L10n.text(.modeGuide, language: .en) == "Guide")

        let zhPrompt = L10n.languageInstruction(uiLanguage: .zhHans, voicePreference: .followUI)
        #expect(zhPrompt.contains("Simplified Chinese"))

        let autoPrompt = L10n.languageInstruction(uiLanguage: .zhHans, voicePreference: .autoDetect)
        #expect(autoPrompt.contains("whichever spoken language"))

        // Verify backward compatibility with pre-i18n config.json lacking appLanguage/voiceLanguagePreference
        let legacyJSON = """
        {
          "operatingMode": "act",
          "dryRun": true
        }
        """
        let decoded = try JSONDecoder().decode(SkyConfiguration.self, from: Data(legacyJSON.utf8))
        #expect(decoded.operatingMode == .act)
        #expect(decoded.dryRun == true)
        #expect(decoded.appLanguage == .system)
        #expect(decoded.voiceLanguagePreference == .followUI)

        // Verify 4-phase Aurora visual state mapping
        #expect(LiveSessionState.idle.visualPhase == .standby)
        #expect(LiveSessionState.listening.visualPhase == .listening)
        #expect(LiveSessionState.connecting.visualPhase == .thinking)
        #expect(LiveSessionState.speaking.visualPhase == .thinking)
        #expect(LiveSessionState.executingFastAction.visualPhase == .executing)
        #expect(LiveSessionState.runningWorkerTask.visualPhase == .executing)
    }

    @Test("SwiftAdaptiveEchoGate suppresses speaker echo during playback and passes headset/loud speech")
    func swiftAdaptiveEchoGateBehavior() {
        var gate = SwiftAdaptiveEchoGate(mode: .speaker, echoRatio: 1.75, minBargeInRMS: 0.08, hangoverSeconds: 0.25)
        gate.observeOutputRMS(0.15, at: 10.0)
        gate.observeOutputRMS(0.15, at: 10.05)

        // Low-level echo during playback & hangover is blocked
        #expect(gate.shouldTransmitInput(micRMS: 0.09, at: 10.08, isOutputPlaying: true) == false)
        #expect(gate.shouldTransmitInput(micRMS: 0.09, at: 10.20, isOutputPlaying: false) == false)

        // Deliberate loud human speech interrupts immediately
        #expect(gate.shouldTransmitInput(micRMS: 0.42, at: 10.08, isOutputPlaying: true) == true)

        // Quiet speech passes once hangover finishes
        #expect(gate.shouldTransmitInput(micRMS: 0.03, at: 10.50, isOutputPlaying: false) == true)

        // Headset mode allows full-duplex always
        gate.mode = .headset
        #expect(gate.shouldTransmitInput(micRMS: 0.03, at: 10.08, isOutputPlaying: true) == true)
    }

    @Test("GeminiLiveClient encodes realtimeInput.audio and realtimeInput.video (not deprecated mediaChunks)")
    func geminiLiveRealtimeInputEncoding() throws {
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let audioJSON = try GeminiLiveClient.buildAudioInputPayloadJSON(pcm)
        #expect(audioJSON.contains("\"audio\""))
        #expect(audioJSON.contains("audio\\/pcm;rate=16000") || audioJSON.contains("audio/pcm;rate=16000"))
        #expect(!audioJSON.contains("mediaChunks"))

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let videoJSON = try GeminiLiveClient.buildVideoInputPayloadJSON(jpeg)
        #expect(videoJSON.contains("\"video\""))
        #expect(videoJSON.contains("image\\/jpeg") || videoJSON.contains("image/jpeg"))
        #expect(!videoJSON.contains("mediaChunks"))
    }

    @Test("WorkerRetryPolicy builds fallback chain for official Gemini endpoints and parses readable errors")
    func workerRetryAndFallbackPolicy() {
        let official = WorkerRetryPolicy.geminiCandidateModels(primary: "gemini-4-hydrogen", baseURL: nil)
        #expect(official == ["gemini-4-hydrogen", "gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-3.7-flash"])

        // Primary already in fallbacks is not duplicated
        let deduped = WorkerRetryPolicy.geminiCandidateModels(primary: "gemini-3.8-flash", baseURL: "https://generativelanguage.googleapis.com")
        #expect(deduped == ["gemini-3.8-flash", "gemini-3.5-flash-lite", "gemini-3.7-flash"])

        // Custom proxy URL stays on explicitly configured model
        let custom = WorkerRetryPolicy.geminiCandidateModels(primary: "my-proxy-model", baseURL: "https://gateway.internal.local")
        #expect(custom == ["my-proxy-model"])

        #expect(WorkerRetryPolicy.shouldTryFallbackModel(forStatusCode: 503) == true)
        #expect(WorkerRetryPolicy.shouldTryFallbackModel(forStatusCode: 429) == true)
        #expect(WorkerRetryPolicy.shouldTryFallbackModel(forStatusCode: 404) == true)
        #expect(WorkerRetryPolicy.shouldTryFallbackModel(forStatusCode: 401) == false)

        let raw503 = #"{"error":{"code":503,"message":"This model is currently experiencing high demand.","status":"UNAVAILABLE"}}"#
        #expect(WorkerRetryPolicy.extractReadableErrorMessage(from: raw503) == "This model is currently experiencing high demand.")
    }

    @Test("DoubaoBinaryProtocol encodes/decodes StartConnection, StartSession, PCM audio, gzip JSON, and error frames")
    func doubaoBinaryProtocolRoundTrip() throws {
        // 1. StartConnection (connection-level event, no sessionID)
        let startConn = DoubaoBinaryProtocol.encodeClientFullRequest(event: .startConnection)
        let decodedConn = DoubaoBinaryProtocol.decodeServerFrame(startConn)
        #expect(decodedConn?.eventCode == DoubaoEventCode.startConnection.rawValue)
        #expect(decodedConn?.sessionOrConnectID == nil)
        #expect(String(data: decodedConn?.payload ?? Data(), encoding: .utf8) == "{}")

        // 2. TaskRequest raw PCM audio frame (session-level)
        let pcm = Data([0x10, 0x20, 0x30, 0x40])
        let audioFrame = DoubaoBinaryProtocol.encodeClientAudioRequest(sessionID: "sess-cn-1", pcm16Data: pcm)
        let decodedAudio = DoubaoBinaryProtocol.decodeServerFrame(audioFrame)
        #expect(decodedAudio?.messageType == DoubaoBinaryProtocol.msgTypeClientAudio)
        #expect(decodedAudio?.eventCode == DoubaoEventCode.taskRequest.rawValue)
        #expect(decodedAudio?.sessionOrConnectID == "sess-cn-1")
        #expect(decodedAudio?.payload == pcm)

        // 3. Server GZIP-compressed ChatResponse frame (event=550)
        let jsonBody = Data(#"{"content":"好的，马上打开抖音"}"#.utf8)
        let gz = try #require(DoubaoBinaryProtocol.gzip(jsonBody))
        var serverFrame = DoubaoBinaryProtocol.buildHeader(
            messageType: DoubaoBinaryProtocol.msgTypeServerFull,
            flags: DoubaoBinaryProtocol.flagWithEvent,
            serialization: DoubaoBinaryProtocol.serializationJSON,
            compression: DoubaoBinaryProtocol.compressionGzip
        )
        var evBE = DoubaoEventCode.chatResponse.rawValue.bigEndian
        withUnsafeBytes(of: &evBE) { serverFrame.append(contentsOf: $0) }
        let sid = Data("sess-cn-1".utf8)
        var sidLen = UInt32(sid.count).bigEndian
        withUnsafeBytes(of: &sidLen) { serverFrame.append(contentsOf: $0) }
        serverFrame.append(sid)
        var gzLen = UInt32(gz.count).bigEndian
        withUnsafeBytes(of: &gzLen) { serverFrame.append(contentsOf: $0) }
        serverFrame.append(gz)

        let decodedServer = try #require(DoubaoBinaryProtocol.decodeServerFrame(serverFrame))
        #expect(decodedServer.eventCode == DoubaoEventCode.chatResponse.rawValue)
        #expect(decodedServer.sessionOrConnectID == "sess-cn-1")
        #expect(decodedServer.payload == jsonBody)

        // 4. Server Error frame (msgType=0xF)
        var errFrame = DoubaoBinaryProtocol.buildHeader(
            messageType: DoubaoBinaryProtocol.msgTypeServerError,
            flags: 0,
            serialization: DoubaoBinaryProtocol.serializationJSON,
            compression: DoubaoBinaryProtocol.compressionNone
        )
        var codeBE = UInt32(45000010).bigEndian
        withUnsafeBytes(of: &codeBE) { errFrame.append(contentsOf: $0) }
        let errBody = Data(#"{"error":"invalid token"}"#.utf8)
        var errLen = UInt32(errBody.count).bigEndian
        withUnsafeBytes(of: &errLen) { errFrame.append(contentsOf: $0) }
        errFrame.append(errBody)

        let decodedErr = try #require(DoubaoBinaryProtocol.decodeServerFrame(errFrame))
        #expect(decodedErr.messageType == DoubaoBinaryProtocol.msgTypeServerError)
        #expect(decodedErr.errorCode == 45000010)
        #expect(decodedErr.payload == errBody)
    }

    @Test("DesktopVoiceIntentRouter routes confirmations, worker steering/cancel, desktop commands, and casual chat")
    func desktopVoiceIntentRouting() {
        #expect(DesktopVoiceIntentRouter.route(utterance: "确认执行", isAwaitingConfirmation: true, isWorkerRunning: true) == .confirm(true))
        #expect(DesktopVoiceIntentRouter.route(utterance: "取消", isAwaitingConfirmation: true, isWorkerRunning: true) == .confirm(false))
        #expect(DesktopVoiceIntentRouter.route(utterance: "停止任务", isAwaitingConfirmation: false, isWorkerRunning: true) == .cancelWorker)
        #expect(DesktopVoiceIntentRouter.route(utterance: "改成选第二个", isAwaitingConfirmation: false, isWorkerRunning: true) == .steerWorker("改成选第二个"))
        #expect(DesktopVoiceIntentRouter.route(utterance: "打开抖音", isAwaitingConfirmation: false, isWorkerRunning: false) == .dispatchWorker("打开抖音"))
        #expect(DesktopVoiceIntentRouter.route(utterance: "帮我看看屏幕上写了什么", isAwaitingConfirmation: false, isWorkerRunning: false) == .dispatchWorker("帮我看看屏幕上写了什么"))
        #expect(DesktopVoiceIntentRouter.route(utterance: "你好呀", isAwaitingConfirmation: false, isWorkerRunning: false) == .none)
    }

    @Test("Doubao provider config persists appID and speaker while remaining compatible with WorkerProviderFactory")
    func doubaoConfigAndFactory() throws {
        let cfg = SkyConfiguration(
            liveProvider: ProviderEndpointConfig(
                kind: .doubao,
                baseURL: ProviderEndpointConfig.defaultDoubaoRealtimeURL,
                model: DoubaoBinaryProtocol.defaultResourceID,
                appID: "12345678",
                speaker: "zh_female_vv_jupiter_bigtts"
            ),
            workerProvider: ProviderEndpointConfig(
                kind: .doubao,
                baseURL: ProviderEndpointConfig.defaultDoubaoArkBaseURL,
                model: "doubao-1-5-vision-pro-32k-250115"
            )
        )
        let data = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(SkyConfiguration.self, from: data)
        #expect(decoded.liveProvider.kind == .doubao)
        #expect(decoded.liveProvider.appID == "12345678")
        #expect(decoded.liveProvider.speaker == "zh_female_vv_jupiter_bigtts")
        #expect(decoded.workerProvider.kind == .doubao)

        let live = RealtimeSessionFactory.makeProvider(config: decoded.liveProvider)
        #expect(live.providerKind == .doubao)
        #expect(live.supportsNativeVision == false)
    }

    @Test("DesktopVoiceIntentRouter routes screen inspection and computer content queries to Worker while keeping greetings on Live")
    func desktopVoiceIntentScreenInspectionQueries() {
        let queries = [
            "我现在电脑上有什么东西？",
            "屏幕上写了什么",
            "当前窗口显示的是什么",
        ]
        for query in queries {
            #expect(
                DesktopVoiceIntentRouter.route(
                    utterance: query,
                    isAwaitingConfirmation: false,
                    isWorkerRunning: false
                ) == .dispatchWorker(query)
            )
        }
        #expect(
            DesktopVoiceIntentRouter.route(
                utterance: "早上好",
                isAwaitingConfirmation: false,
                isWorkerRunning: false
            ) == .none
        )
    }

    @Test("WorkerTaskRunner stops immediately in 1 call when provider returns action == nil and isCompleted == false")
    func workerTaskRunnerImmediateStopOnAmbiguousCommand() async {
        let runner = WorkerTaskRunner()
        let recorder = ActionRecorder()
        let provider = ScriptedWorkerProvider(steps: [
            WorkerStepResult(
                thought: "用户只说帮我打开，未指定应用",
                action: nil,
                isCompleted: false,
                summary: "你想打开哪个软件？"
            ),
        ])

        let geom = DisplayGeometry(displayID: 1, globalFrame: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
        let env = WorkerEnvironment(
            observe: {
                WorkerSnapshotBundle(
                    screenshotJPEG: nil,
                    axSnapshot: nil,
                    displayGeometry: geom,
                    desktopContext: "Open Apps: 抖音, Safari"
                )
            },
            safetyContext: { target, intent in
                SafetyEvaluationContext(mode: .act, targetElement: target, spokenIntent: intent)
            },
            requestConfirmation: { _, _, _ in false },
            showAnnotation: { item in
                await recorder.recordAnnotation(item)
            },
            executeAction: { action, _, _ in
                await recorder.recordExecution(action)
            },
            onProgress: { _ in }
        )

        let outcome = await runner.runTask(goal: "帮我打开", provider: provider, maxSteps: 5, environment: env)
        #expect(outcome == .completed(summary: "你想打开哪个软件？", stepsExecuted: 0))

        let observations = await provider.receivedObservations
        #expect(observations.count == 1)
        #expect(observations[0].desktopContext == "Open Apps: 抖音, Safari")

        let executed = await recorder.executed
        #expect(executed.isEmpty)
    }

    @Test("WorkerResponseParser.buildUserPrompt embeds desktopContext when provided")
    func workerPromptEmbedsDesktopContext() {
        let obs = WorkerObservation(
            goal: "我现在电脑上有什么东西？",
            stepIndex: 1,
            screenshotJPEG: nil,
            displayGeometry: DisplayGeometry(displayID: 1, globalFrame: ScreenRect(x: 0, y: 0, width: 1440, height: 900)),
            axSnapshot: nil,
            desktopContext: "Open Apps: 抖音, Safari"
        )
        let prompt = WorkerResponseParser.buildUserPrompt(for: obs)
        #expect(prompt.contains("Desktop Context:"))
        #expect(prompt.contains("Open Apps: 抖音, Safari"))
    }

    @Test("Doubao StartSession payload includes screen-awareness guard and DoubaoBinaryProtocol round-trips ChatTTSText (500)")
    func doubaoScreenAwarenessGuardAndChatTTSTextFraming() throws {
        let startPayloadData = try DoubaoRealtimeClient().buildStartSessionPayload(systemInstruction: "test")
        let startPayloadText = try #require(String(data: startPayloadData, encoding: .utf8))
        #expect(startPayloadText.contains("绝对禁止"))
        #expect(startPayloadText.contains("我看不到你的屏幕"))

        let root = try #require(JSONSerialization.jsonObject(with: startPayloadData) as? [String: Any])
        let dialog = try #require(root["dialog"] as? [String: Any])
        let systemRole = try #require(dialog["system_role"] as? String)
        #expect(systemRole.contains("test"))
        #expect(systemRole.contains("绝对禁止"))
        #expect(systemRole.contains("我看不到你的屏幕"))

        #expect(DoubaoEventCode.chatTTSText.rawValue == 500)
        let ttsJSON = Data(#"{"start":true,"end":false,"content":"当前屏幕打开了抖音和 Safari。"}"#.utf8)
        let ttsFrame = DoubaoBinaryProtocol.encodeClientFullRequest(
            event: .chatTTSText,
            sessionID: "sess-tts-500",
            payloadData: ttsJSON
        )
        let decoded = try #require(DoubaoBinaryProtocol.decodeServerFrame(ttsFrame))
        #expect(decoded.messageType == DoubaoBinaryProtocol.msgTypeClientFull)
        #expect(decoded.eventCode == 500)
        #expect(decoded.eventCode == DoubaoEventCode.chatTTSText.rawValue)
        #expect(decoded.sessionOrConnectID == "sess-tts-500")
        #expect(decoded.payload == ttsJSON)

        let decodedJSON = try #require(JSONSerialization.jsonObject(with: decoded.payload) as? [String: Any])
        #expect(decodedJSON["start"] as? Bool == true)
        #expect(decodedJSON["end"] as? Bool == false)
        #expect(decodedJSON["content"] as? String == "当前屏幕打开了抖音和 Safari。")
    }

    // MARK: - Regression tests for the 00:11–00:17 live freeze (#14)

    @Test("VoiceAudioPipeline survives concurrent enqueueOutputPCM24k + flushPlayback stress without deadlock and counts generations exactly")
    func voiceAudioPipelineConcurrentFlushStress() {
        let pipeline = VoiceAudioPipeline()
        let pcm = Data(repeating: 0x10, count: 480) // 240 PCM16 samples @ 24kHz
        let iterations = 600
        let expectedFlushes = (0..<iterations).filter { $0 % 3 == 0 }.count
        let startGeneration = pipeline.currentPlaybackGeneration

        DispatchQueue.concurrentPerform(iterations: iterations) { i in
            switch i % 3 {
            case 0:
                pipeline.flushPlayback()
            case 1:
                pipeline.enqueueOutputPCM24k(pcm)
            default:
                _ = pipeline.currentPendingPlaybackBuffers
                _ = pipeline.currentPlaybackGeneration
            }
        }

        // Every flush bumps the generation exactly once under the lock (no lost updates, no deadlock).
        #expect(pipeline.currentPlaybackGeneration == startGeneration &+ UInt64(expectedFlushes))
        // Engine never started: enqueue must not leak pending buffers that could wedge the echo gate.
        #expect(pipeline.currentPendingPlaybackBuffers == 0)

        pipeline.flushPlayback()
        #expect(pipeline.currentPlaybackGeneration == startGeneration &+ UInt64(expectedFlushes + 1))
        pipeline.stop() // no-op when not running; must not hang
        #expect(pipeline.currentPendingPlaybackBuffers == 0)
    }

    @Test("LiveOutputSuppressionState keeps blind-reply suppression through barge-in while Worker runs and re-arms on steerWorker")
    func liveOutputSuppressionStateTransitions() {
        var state = LiveOutputSuppressionState()
        #expect(state.isSuppressed == false)

        // Casual chat never suppresses or flushes.
        let greeting = DesktopVoiceIntentRouter.route(utterance: "早上好", isAwaitingConfirmation: false, isWorkerRunning: false)
        #expect(state.applyRoutedIntent(greeting) == false)
        #expect(state.isSuppressed == false)

        // Dispatch: suppress + flush.
        let dispatch = DesktopVoiceIntentRouter.route(utterance: "帮我打开谷歌吧。", isAwaitingConfirmation: false, isWorkerRunning: false)
        #expect(dispatch == .dispatchWorker("帮我打开谷歌吧。"))
        #expect(state.applyRoutedIntent(dispatch) == true)
        #expect(state.isSuppressed == true)

        // Barge-in while the Worker is still running must NOT leak Doubao blind replies.
        state.handleInterrupted(isWorkerRunning: true)
        #expect(state.isSuppressed == true)

        // Mid-task steering re-arms suppression and requests a playback flush.
        let steer = DesktopVoiceIntentRouter.route(utterance: "然后给我搜索。", isAwaitingConfirmation: false, isWorkerRunning: true)
        #expect(steer == .steerWorker("然后给我搜索。"))
        state.handleInterrupted(isWorkerRunning: false) // simulate a lost suppression
        #expect(state.isSuppressed == false)
        #expect(state.applyRoutedIntent(steer) == true)
        #expect(state.isSuppressed == true)

        // Confirmation answers do not change suppression or flush.
        #expect(state.applyRoutedIntent(.confirm(true)) == false)
        #expect(state.isSuppressed == true)

        // Cancelling the Worker releases suppression without a flush request.
        let cancel = DesktopVoiceIntentRouter.route(utterance: "停止任务", isAwaitingConfirmation: false, isWorkerRunning: true)
        #expect(cancel == .cancelWorker)
        #expect(state.applyRoutedIntent(cancel) == false)
        #expect(state.isSuppressed == false)

        // Once idle, barge-in resets and reset() always clears.
        _ = state.applyRoutedIntent(.dispatchWorker("看看屏幕上写了什么"))
        state.handleInterrupted(isWorkerRunning: false)
        #expect(state.isSuppressed == false)
        _ = state.applyRoutedIntent(.steerWorker("换一个"))
        state.reset()
        #expect(state.isSuppressed == false)
    }

    @Test("InputExecutor resolves Chinese localized app aliases (邮件 -> Mail, 谷歌 -> Google Chrome, 哔哩哔哩 -> Bilibili)")
    func inputExecutorChineseAppAliasResolution() {
        let mail = InputExecutor.candidateAppIdentifiers(for: "邮件")
        #expect(mail.first == "邮件")
        #expect(mail.contains("Mail"))
        #expect(mail.contains("com.apple.mail"))

        let google = InputExecutor.candidateAppIdentifiers(for: "谷歌")
        #expect(google.contains("Google Chrome"))
        #expect(google.contains("com.google.Chrome"))
        #expect(InputExecutor.candidateAppIdentifiers(for: "谷歌浏览器").contains("Google Chrome"))

        let bili = InputExecutor.candidateAppIdentifiers(for: "  哔哩哔哩 ")
        #expect(bili.first == "哔哩哔哩")
        #expect(bili.contains("Bilibili"))

        // English names are matched case-insensitively and the original stays first.
        let chrome = InputExecutor.candidateAppIdentifiers(for: "Chrome")
        #expect(chrome.first == "Chrome")
        #expect(chrome.contains("com.google.Chrome"))

        #expect(InputExecutor.candidateAppIdentifiers(for: "系统设置").contains("com.apple.systempreferences"))
        #expect(InputExecutor.candidateAppIdentifiers(for: "Notion") == ["Notion"])
        #expect(InputExecutor.candidateAppIdentifiers(for: "   ").isEmpty)

        // No duplicate candidates.
        for name in ["邮件", "谷歌", "哔哩哔哩", "chrome", "抖音"] {
            let list = InputExecutor.candidateAppIdentifiers(for: name)
            #expect(Set(list).count == list.count)
        }
    }

    @Test("DoubaoRealtimeClient only resets reconnect backoff on real dialog frames")
    func doubaoReconnectBackoffResetsOnlyOnDialogFrames() async {
        let client = DoubaoRealtimeClient()
        func frame(_ event: DoubaoEventCode, _ json: String = "{}") -> DoubaoDecodedFrame {
            DoubaoDecodedFrame(
                messageType: DoubaoBinaryProtocol.msgTypeServerFull,
                eventCode: event.rawValue,
                payload: Data(json.utf8)
            )
        }

        await client.simulateReconnectAttemptCount(3)
        // Control/end frames from a dead-upstream session must NOT reset backoff.
        await client.ingestServerFrame(frame(.chatEnded))
        await client.ingestServerFrame(frame(.ttsEnded))
        await client.ingestServerFrame(frame(.sessionStarted))
        #expect(await client.currentConsecutiveReconnects() == 3)

        await client.ingestServerFrame(frame(.chatResponse, #"{"content":"好的"}"#))
        #expect(await client.currentConsecutiveReconnects() == 0)

        await client.simulateReconnectAttemptCount(2)
        await client.ingestServerFrame(frame(.asrInfo))
        #expect(await client.currentConsecutiveReconnects() == 0)

        await client.simulateReconnectAttemptCount(4)
        await client.ingestServerFrame(frame(.asrResponse, #"{"results":[{"text":"你好","is_interim":true}]}"#))
        #expect(await client.currentConsecutiveReconnects() == 0)

        await client.simulateReconnectAttemptCount(5)
        let audio = DoubaoDecodedFrame(
            messageType: DoubaoBinaryProtocol.msgTypeServerAudio,
            eventCode: DoubaoEventCode.ttsResponse.rawValue,
            payload: Data([0x01, 0x02, 0x03, 0x04])
        )
        await client.ingestServerFrame(audio)
        #expect(await client.currentConsecutiveReconnects() == 0)

        // Session-terminating frames request a reconnect instead of silently wedging.
        let reason = await client.ingestServerFrame(frame(.sessionFailed, #"{"error":"DialogAudioIdleTimeoutError"}"#))
        #expect(reason?.contains("Session closed") == true)
    }

    @Test("DoubaoRealtimeClient retains lastDirectTTSText across trailing prior-turn chatEnded/ttsEnded and dedupes echoes")
    func doubaoDirectTTSGuardRetention() async {
        let client = DoubaoRealtimeClient()
        func frame(_ event: DoubaoEventCode, _ json: String = "{}") -> DoubaoDecodedFrame {
            DoubaoDecodedFrame(
                messageType: DoubaoBinaryProtocol.msgTypeServerFull,
                eventCode: event.rawValue,
                payload: Data(json.utf8)
            )
        }
        let spoken = "已经帮你打开谷歌啦。"

        await client.recordDirectTTSText("  \(spoken)  ")
        #expect(await client.currentLastDirectTTSText() == spoken)

        // Trailing end frames from the superseded blind-reply turn must not wipe the guard.
        await client.ingestServerFrame(frame(.chatEnded))
        await client.ingestServerFrame(frame(.ttsEnded))
        #expect(await client.currentLastDirectTTSText() == spoken)

        // Server echo of our ChatTTSText text is suppressed; unrelated text still flows.
        await client.ingestServerFrame(frame(.chatResponse, #"{"content":"已经帮你打开谷歌啦"}"#))
        await client.ingestServerFrame(frame(.chatResponse, #"{"content":"还有什么需要吗？"}"#))
        var iterator = client.events.makeAsyncIterator()
        let firstEvent = await iterator.next()
        if case .outputTranscript(let text, let isFinal) = firstEvent {
            #expect(text == "还有什么需要吗？")
            #expect(isFinal == false)
        } else {
            Issue.record("Expected first emitted event to be the non-echo outputTranscript, got \(String(describing: firstEvent))")
        }

        // Our own ChatTTSText sentence starts, then its ttsEnded releases the guard.
        await client.ingestServerFrame(frame(.ttsSentenceStart, #"{"tts_type":"chat_tts_text","text":"已经帮你打开谷歌啦。"}"#))
        #expect(await client.currentLastDirectTTSText() == spoken)
        await client.ingestServerFrame(frame(.ttsEnded))
        #expect(await client.currentLastDirectTTSText() == "")

        // A fresh user barge-in (ASRInfo) always clears a pending guard.
        await client.recordDirectTTSText("你想打开哪个软件？")
        #expect(await client.currentLastDirectTTSText() == "你想打开哪个软件？")
        await client.ingestServerFrame(frame(.asrInfo))
        #expect(await client.currentLastDirectTTSText() == "")
    }
}
