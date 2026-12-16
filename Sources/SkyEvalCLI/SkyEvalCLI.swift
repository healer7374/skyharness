import Foundation
import SkyCore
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
