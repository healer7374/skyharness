import Foundation
import SkyCore
import SkyLive
import SkyTrace
import SkyWorker

@main
struct SkyEvalCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            return
        }

        switch command {
        case "list":
            let baseDir = optionValue("--dir", in: args).map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? TraceRecorder.defaultBaseDirectory()
            let sessions = TraceLoader.listSessions(in: baseDir)
            if sessions.isEmpty {
                print("No trace sessions found in \(baseDir.path)")
                return
            }
            print("Found \(sessions.count) trace session(s) in \(baseDir.path):")
            for session in sessions {
                let started = session.startedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
                print("  - \(session.sessionID) | events=\(session.eventCount) | started=\(started)")
            }

        case "inspect":
            guard args.count >= 2 else {
                fputs("Usage: skyharness-eval inspect <session-directory>\n", stderr)
                exit(1)
            }
            let dirURL = URL(fileURLWithPath: args[1], isDirectory: true)
            do {
                let events = try TraceLoader.loadEvents(from: dirURL)
                print("Session: \(dirURL.lastPathComponent) (\(events.count) events)")
                for (index, event) in events.enumerated() {
                    let latency = event.latencyMs.map { " [\($0)ms]" } ?? ""
                    let snap = event.snapshotFileName.map { " (snapshot: \($0))" } ?? ""
                    print("  \(index + 1). [\(event.kind.rawValue)]\(latency) \(event.summary)\(snap)")
                }
            } catch {
                fputs("Failed to read trace: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "bench":
            await runBenchmark(args: Array(args.dropFirst()))

        case "check-config":
            let store = KeychainCredentialStore()
            print("SkyHarness Provider Credentials Status:")
            for provider in ProviderKind.allCases {
                let configured = store.apiKey(for: provider) != nil
                print("  - \(provider.displayName) (\(provider.environmentVariableName)): \(configured ? "configured" : "missing")")
            }

        case "verify-gemini":
            await verifyGeminiConnectivity(args: Array(args.dropFirst()))

        default:
            printUsage()
        }
    }

    private static func runBenchmark(args: [String]) async {
        guard let sessionPath = args.first, !sessionPath.hasPrefix("--") else {
            fputs("Usage: skyharness-eval bench <session-dir> [--provider gemini|anthropic|openai-compatible|mock] [--model <id>] [--base-url <url>] [--goal <text>]\n", stderr)
            exit(1)
        }

        let dirURL = URL(fileURLWithPath: sessionPath, isDirectory: true)
        let providerName = optionValue("--provider", in: args) ?? "mock"
        let modelID = optionValue("--model", in: args) ?? defaultModel(for: providerName)
        let baseURL = optionValue("--base-url", in: args)
        let goal = optionValue("--goal", in: args) ?? "Inspect current screen and propose the next helpful desktop step."

        do {
            let events = try TraceLoader.loadEvents(from: dirURL)
            let frameEvents = events.filter { $0.kind == .screenCaptured && $0.snapshotFileName != nil }
            let axEvents = events.filter { $0.kind == .axCaptured && $0.snapshotFileName != nil }

            let sampleCount = max(frameEvents.count, axEvents.count, 1)
            let safety = SafetyPolicyEngine()
            let provider = makeBenchProvider(name: providerName, model: modelID, baseURL: baseURL)

            print("Benchmarking session '\(dirURL.lastPathComponent)' with provider=\(providerName) model=\(modelID) samples=\(sampleCount)")
            var latencies: [Int] = []
            var validCount = 0

            for idx in 0..<sampleCount {
                let jpegData: Data? = if idx < frameEvents.count, let file = frameEvents[idx].snapshotFileName {
                    try? Data(contentsOf: dirURL.appendingPathComponent(file))
                } else {
                    nil
                }
                let axSnapshot: AXWindowSnapshot? = if idx < axEvents.count, let file = axEvents[idx].snapshotFileName,
                   let data = try? Data(contentsOf: dirURL.appendingPathComponent(file)) {
                    decodeAXSnapshot(data)
                } else {
                    nil
                }

                let obs = WorkerObservation(
                    goal: goal,
                    stepIndex: idx + 1,
                    screenshotJPEG: jpegData,
                    displayGeometry: DisplayGeometry(displayID: 1, globalFrame: ScreenRect(x: 0, y: 0, width: 1440, height: 900)),
                    axSnapshot: axSnapshot
                )

                do {
                    let result = try await provider.planNextStep(observation: obs)
                    validCount += 1
                    latencies.append(result.latencyMs)
                    let decision: String = if let action = result.action {
                        "\(safety.evaluate(action: action, context: SafetyEvaluationContext(mode: .act)))"
                    } else {
                        "no-action"
                    }
                    print("  Sample \(idx + 1): latency=\(result.latencyMs)ms | completed=\(result.isCompleted) | safety=\(decision) | thought=\"\(result.thought.prefix(70))\"")
                } catch {
                    print("  Sample \(idx + 1): ERROR \(error.localizedDescription)")
                }
            }

            let avgLatency = latencies.isEmpty ? 0 : latencies.reduce(0, +) / latencies.count
            print("Summary: valid=\(validCount)/\(sampleCount) | avgLatency=\(avgLatency)ms")
        } catch {
            fputs("Benchmark failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func makeBenchProvider(name: String, model: String, baseURL: String?) -> any WorkerModelProvider {
        switch name.lowercased() {
        case "gemini":
            return WorkerProviderFactory.makeProvider(config: ProviderEndpointConfig(kind: .gemini, baseURL: baseURL, model: model))
        case "anthropic", "claude":
            return WorkerProviderFactory.makeProvider(config: ProviderEndpointConfig(kind: .anthropic, baseURL: baseURL, model: model))
        case "openai", "openai-compatible":
            return WorkerProviderFactory.makeProvider(config: ProviderEndpointConfig(kind: .openAICompatible, baseURL: baseURL, model: model))
        default:
            return OfflineMockWorkerProvider(model: model)
        }
    }

    private static func defaultModel(for providerName: String) -> String {
        switch providerName.lowercased() {
        case "gemini": return "gemini-4-hydrogen"
        case "anthropic", "claude": return "claude-sonnet-4-20250514"
        case "openai", "openai-compatible": return "gpt-4.1"
        default: return "offline-mock-v1"
        }
    }

    private static func decodeAXSnapshot(_ data: Data) -> AXWindowSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AXWindowSnapshot.self, from: data)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    private static func verifyGeminiConnectivity(args: [String]) async {
        let store = KeychainCredentialStore()
        guard let apiKey = store.apiKey(for: .gemini), !apiKey.isEmpty else {
            fputs("Gemini API key is missing. Save it in SkyHarness -> Models & Keys or export GEMINI_API_KEY.\n", stderr)
            exit(1)
        }
        let baseURL = (optionValue("--base-url", in: args) ?? "https://generativelanguage.googleapis.com")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(baseURL)/v1beta/models?key=\(apiKey)&pageSize=100") else {
            fputs("Invalid base URL: \(baseURL)\n", stderr)
            exit(1)
        }

        let started = Date()
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            let latencyMs = Int(Date().timeIntervalSince(started) * 1000)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let body = String(data: data, encoding: .utf8) ?? ""
                fputs("Gemini API returned HTTP \(http.statusCode) (\(latencyMs)ms): \(body.prefix(300))\n", stderr)
                exit(1)
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = root["models"] as? [[String: Any]] else {
                fputs("Unexpected response format from Gemini API.\n", stderr)
                exit(1)
            }

            var allNames: Set<String> = []
            var liveModels: [String] = []
            var gemini4And38Workers: [String] = []
            for model in models {
                let rawName = (model["name"] as? String) ?? ""
                let shortName = rawName.replacingOccurrences(of: "models/", with: "")
                allNames.insert(shortName)
                let methods = (model["supportedGenerationMethods"] as? [String]) ?? []
                if methods.contains("bidiGenerateContent") || shortName.contains("live") || shortName.contains("native-audio") {
                    liveModels.append(shortName)
                }
                if methods.contains("generateContent"),
                   (shortName.contains("gemini-4") || shortName.contains("gemini-3.8") || shortName.contains("computer-use")) {
                    gemini4And38Workers.append(shortName)
                }
            }

            let savedCfg = ConfigurationStore().load()
            let liveOK = allNames.contains(savedCfg.liveProvider.model)
            let workerOK = allNames.contains(savedCfg.workerProvider.model)

            print("✓ Gemini API connected successfully (\(latencyMs)ms, \(models.count) models visible)")
            print("Configured Live model '\(savedCfg.liveProvider.model)': \(liveOK ? "AVAILABLE" : "NOT FOUND")")
            print("Configured Worker model '\(savedCfg.workerProvider.model)': \(workerOK ? "AVAILABLE" : "NOT FOUND")")
            print("Live (BidiGenerateContent) models (\(liveModels.count)):")
            for m in liveModels.sorted() {
                print("  - \(m)")
            }
            print("Gemini 4 / 3.8 / Computer-Use Worker models (\(gemini4And38Workers.count)):")
            for m in gemini4And38Workers.sorted() {
                print("  - \(m)")
            }

            // Real WebSocket setup handshake check against configured Live model
            let wsBase = baseURL
                .replacingOccurrences(of: "https://", with: "wss://")
                .replacingOccurrences(of: "http://", with: "ws://")
            let wsURLString = "\(wsBase)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(apiKey)"
            if let wsURL = URL(string: wsURLString) {
                print("Testing real WebSocket setup handshake with '\(savedCfg.liveProvider.model)'...")
                let wsTask = URLSession(configuration: .default).webSocketTask(with: wsURL)
                wsTask.resume()
                let client = GeminiLiveClient(endpoint: savedCfg.liveProvider, credentialStore: store)
                let setupText = try client.buildSetupPayloadJSON(
                    systemInstruction: GeminiLiveClient.defaultSystemInstruction(
                        mode: .guide,
                        uiLanguage: savedCfg.appLanguage.resolved(),
                        voicePreference: savedCfg.voiceLanguagePreference
                    )
                )
                try await wsTask.send(.string(setupText))
                let reply = try await wsTask.receive()
                switch reply {
                case .string(let s):
                    print("✓ Live WebSocket handshake reply: \(s.prefix(200))")
                case .data(let d):
                    let preview = String(data: d, encoding: .utf8) ?? "<binary \(d.count) bytes>"
                    print("✓ Live WebSocket handshake reply: \(preview.prefix(200))")
                @unknown default:
                    print("✓ Live WebSocket handshake received unknown frame")
                }

                if args.contains("--test-turn") {
                    print("Sending real PCM16 audio chunk + text turn to '\(savedCfg.liveProvider.model)'...")
                    let silencePCM = Data(repeating: 0, count: 3200)
                    let audioPayload: [String: Any] = [
                        "realtimeInput": [
                            "mediaChunks": [
                                [
                                    "mimeType": "audio/pcm;rate=16000",
                                    "data": silencePCM.base64EncodedString(),
                                ],
                            ],
                        ],
                    ]
                    let audioText = String(data: try JSONSerialization.data(withJSONObject: audioPayload), encoding: .utf8)!
                    try await wsTask.send(.string(audioText))

                    let turnPayload: [String: Any] = [
                        "clientContent": [
                            "turns": [
                                ["role": "user", "parts": [["text": "你好，请简短说一句收到"]]],
                            ],
                            "turnComplete": true,
                        ],
                    ]
                    let turnText = String(data: try JSONSerialization.data(withJSONObject: turnPayload), encoding: .utf8)!
                    try await wsTask.send(.string(turnText))

                    var audioBytesReceived = 0
                    var transcripts: [String] = []
                    for _ in 0..<8 {
                        let msg = try await wsTask.receive()
                        let rawData: Data
                        switch msg {
                        case .string(let s): rawData = Data(s.utf8)
                        case .data(let d): rawData = d
                        @unknown default: continue
                        }
                        let preview = String(data: rawData, encoding: .utf8) ?? ""
                        let parsed = GeminiLiveClient.parseServerMessage(rawData)
                        for ev in parsed {
                            switch ev {
                            case .audioOutputPCM(let pcm): audioBytesReceived += pcm.count
                            case .outputTranscript(let t, _): transcripts.append(t)
                            default: break
                            }
                        }
                        if preview.contains("\"turnComplete\"") {
                            break
                        }
                    }
                    print("✓ Live turn response OK: audioBytes=\(audioBytesReceived) transcripts=\(transcripts.joined())")
                }
                wsTask.cancel(with: .normalClosure, reason: nil)
            }
        } catch {
            fputs("Network error connecting to Gemini API: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        skyharness-eval — Offline trace inspection & model benchmark harness

        Commands:
          list [--dir <path>]             List recorded session traces
          inspect <session-dir>           Print timeline, latencies, and snapshots of a trace
          bench <session-dir> [options]   Replay recorded snapshots against Gemini / Claude / OpenAI-Compat / Mock
            --provider <gemini|anthropic|openai-compatible|mock>
            --model <model-id>
            --base-url <custom-url>
            --goal "<task goal>"
          check-config                    Verify Gemini / Anthropic / OpenAI-Compatible credentials
          verify-gemini [--base-url <url>] Test Gemini API connectivity & list available Live/Worker models
        """)
    }
}

private struct OfflineMockWorkerProvider: WorkerModelProvider {
    let endpoint: ProviderEndpointConfig

    init(model: String) {
        self.endpoint = ProviderEndpointConfig(kind: .gemini, baseURL: nil, model: model)
    }

    func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        WorkerStepResult(
            thought: "Mock evaluation step \(observation.stepIndex) for '\(observation.goal)'",
            action: .click(point: NormalizedPoint(x: 500, y: 500), targetHint: "Mock Target"),
            isCompleted: false,
            summary: nil,
            latencyMs: 1
        )
    }
}
