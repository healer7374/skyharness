import Foundation
import SkyCore

public enum GeminiLiveError: Error, LocalizedError, Sendable {
    case missingAPIKey
    case invalidEndpointURL(String)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Gemini API key is missing. Set GEMINI_API_KEY or save it in SkyHarness Settings."
        case .invalidEndpointURL(let raw):
            return "Invalid Gemini Live WebSocket endpoint URL: \(raw)"
        case .notConnected:
            return "Gemini Live session is not connected."
        }
    }
}

/// Pure, unit-testable exponential backoff policy for Gemini Live session reconnection.
public struct ReconnectBackoffPolicy: Sendable, Equatable {
    public var maxAttempts: Int
    public var baseDelaySeconds: Double
    public var maxDelaySeconds: Double

    public init(maxAttempts: Int = 5, baseDelaySeconds: Double = 1.0, maxDelaySeconds: Double = 16.0) {
        self.maxAttempts = max(0, maxAttempts)
        self.baseDelaySeconds = max(0.2, baseDelaySeconds)
        self.maxDelaySeconds = max(baseDelaySeconds, maxDelaySeconds)
    }

    public func delay(forAttempt attempt: Int) -> Double? {
        guard attempt >= 1, attempt <= maxAttempts else { return nil }
        let raw = baseDelaySeconds * pow(2.0, Double(attempt - 1))
        return min(raw, maxDelaySeconds)
    }

    public static func isNonRetryableError(_ message: String) -> Bool {
        let lower = message.lowercased()
        let markers = [
            "401", "403", "unauthorized", "forbidden",
            "api_key_invalid", "invalid api key", "permission_denied",
        ]
        return markers.contains { lower.contains($0) }
    }
}

/// Front-end `RealtimeSessionProvider` backed by the Google Gemini Live Bidi WebSocket API.
/// Supports real-time 16kHz PCM audio upload, adaptive JPEG screen frames, 24kHz PCM playback,
/// live transcripts, barge-in interruption, `sessionResumption` handles, and exponential backoff reconnect.
public actor GeminiLiveClient: RealtimeSessionProvider {
    public nonisolated let providerKind: ProviderKind = .gemini
    public nonisolated let events: AsyncStream<RealtimeSessionEvent>

    private let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore
    private let backoffPolicy: ReconnectBackoffPolicy
    private let continuation: AsyncStream<RealtimeSessionEvent>.Continuation

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var activeSystemInstruction: String = ""
    private var activeAPIKey: String = ""
    private var resumptionHandle: String?
    private var userInitiatedDisconnect = false
    private var consecutiveReconnects = 0
    private var isSetupComplete = false

    public init(
        endpoint: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-4-live"
        ),
        credentialStore: CredentialStore = KeychainCredentialStore(),
        backoffPolicy: ReconnectBackoffPolicy = ReconnectBackoffPolicy()
    ) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
        self.backoffPolicy = backoffPolicy
        var captured: AsyncStream<RealtimeSessionEvent>.Continuation!
        self.events = AsyncStream { continuation in
            captured = continuation
        }
        self.continuation = captured
    }

    public func connect(systemInstruction: String) async throws {
        guard let apiKey = credentialStore.apiKey(for: .gemini), !apiKey.isEmpty else {
            throw GeminiLiveError.missingAPIKey
        }
        self.activeSystemInstruction = systemInstruction
        self.activeAPIKey = apiKey
        self.userInitiatedDisconnect = false
        self.consecutiveReconnects = 0
        try await openSocketAndSetup()
    }

    public func disconnect() async {
        userInitiatedDisconnect = true
        isSetupComplete = false
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        resumptionHandle = nil
        continuation.yield(.disconnected(reason: "Client disconnected"))
    }

    public static func buildAudioInputPayload(_ pcm16Data: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16Data.base64EncodedString(),
                ],
            ],
        ]
    }

    public static func buildVideoInputPayload(_ jpegData: Data) -> [String: Any] {
        [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegData.base64EncodedString(),
                ],
            ],
        ]
    }

    public nonisolated static func buildAudioInputPayloadJSON(_ pcm16Data: Data) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: buildAudioInputPayload(pcm16Data))
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public nonisolated static func buildVideoInputPayloadJSON(_ jpegData: Data) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: buildVideoInputPayload(jpegData))
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public func sendAudioPCM(_ pcm16Data: Data) async throws {
        guard webSocketTask != nil, isSetupComplete else { return }
        try await sendJSON(Self.buildAudioInputPayload(pcm16Data))
    }

    public func sendVideoFrameJPEG(_ jpegData: Data) async throws {
        guard webSocketTask != nil, isSetupComplete else { return }
        try await sendJSON(Self.buildVideoInputPayload(jpegData))
    }

    /// Signals start/end of user speech in Push-to-Talk mode.
    public func sendActivitySignal(active: Bool) async throws {
        let key = active ? "activityStart" : "activityEnd"
        let payload: [String: Any] = [
            "realtimeInput": [
                key: [String: Any](),
            ],
        ]
        try await sendJSON(payload)
    }

    public func sendTextTurn(_ text: String) async throws {
        let payload: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [["text": text]],
                    ],
                ],
                "turnComplete": true,
            ],
        ]
        try await sendJSON(payload)
    }

    public func sendToolResponse(_ response: RealtimeToolResponse) async throws {
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [
                    [
                        "id": response.callID,
                        "name": response.name,
                        "response": [
                            "result": response.outputJSON,
                            "isError": response.isError,
                        ],
                    ],
                ],
            ],
        ]
        try await sendJSON(payload)
    }

    // MARK: - Socket Lifecycle & Auto-Reconnect

    private func openSocketAndSetup() async throws {
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        isSetupComplete = false

        let url = try buildWebSocketURL(apiKey: activeAPIKey)
        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        let setupPayload = buildSetupPayload(
            systemInstruction: activeSystemInstruction,
            resumptionHandle: resumptionHandle
        )
        try await sendJSON(setupPayload)

        // Wait for the server's setupComplete handshake before streaming audio/video frames.
        let handshakeMsg = try await task.receive()
        switch handshakeMsg {
        case .string(let s):
            _ = Self.parseServerMessage(Data(s.utf8))
        case .data(let d):
            _ = Self.parseServerMessage(d)
        @unknown default:
            break
        }
        isSetupComplete = true

        consecutiveReconnects = 0
        continuation.yield(.connected)
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(for: task)
        }
    }

    private func receiveLoop(for task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data?
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                if let data {
                    for event in Self.parseServerMessage(data) {
                        if case .sessionResumptionHandleUpdated(let handle) = event {
                            self.resumptionHandle = handle
                        }
                        continuation.yield(event)
                        if case .serverGoAway = event {
                            await attemptReconnect(reason: "Server requested graceful reconnect (goAway)")
                            return
                        }
                    }
                }
            } catch {
                if Task.isCancelled || userInitiatedDisconnect {
                    return
                }
                let errMsg = error.localizedDescription
                if ReconnectBackoffPolicy.isNonRetryableError(errMsg) {
                    continuation.yield(.error("Authentication failed: \(errMsg)"))
                    continuation.yield(.disconnected(reason: errMsg))
                    return
                }
                await attemptReconnect(reason: errMsg)
                return
            }
        }
    }

    private func attemptReconnect(reason: String) async {
        guard !userInitiatedDisconnect else { return }
        webSocketTask = nil

        while !Task.isCancelled && !userInitiatedDisconnect {
            consecutiveReconnects += 1
            guard let delay = backoffPolicy.delay(forAttempt: consecutiveReconnects) else {
                continuation.yield(.error("Reconnect exhausted after \(backoffPolicy.maxAttempts) attempts: \(reason)"))
                continuation.yield(.disconnected(reason: reason))
                return
            }
            continuation.yield(.reconnecting(attempt: consecutiveReconnects, delaySeconds: delay))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled && !userInitiatedDisconnect else { return }

            do {
                try await openSocketAndSetup()
                return
            } catch {
                let msg = error.localizedDescription
                if ReconnectBackoffPolicy.isNonRetryableError(msg) {
                    continuation.yield(.error("Authentication failed: \(msg)"))
                    continuation.yield(.disconnected(reason: msg))
                    return
                }
            }
        }
    }

    // MARK: - Testable Protocol Parser

    /// Pure parser decoding a Gemini Live Bidi WebSocket JSON frame into `RealtimeSessionEvent`s.
    public static func parseServerMessage(_ data: Data) -> [RealtimeSessionEvent] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var parsed: [RealtimeSessionEvent] = []

        if let resumption = root["sessionResumptionUpdate"] as? [String: Any],
           let newHandle = resumption["newHandle"] as? String, !newHandle.isEmpty {
            parsed.append(.sessionResumptionHandleUpdated(newHandle))
        }

        if let goAway = root["goAway"] as? [String: Any] {
            let seconds = parseDurationSeconds(goAway["timeLeft"] as? String)
            parsed.append(.serverGoAway(timeLeftSeconds: seconds))
        }

        if let serverContent = root["serverContent"] as? [String: Any] {
            if let interrupted = serverContent["interrupted"] as? Bool, interrupted {
                parsed.append(.interrupted)
            }
            if let inputTranscription = serverContent["inputTranscription"] as? [String: Any],
               let text = inputTranscription["text"] as? String, !text.isEmpty {
                let finished = (inputTranscription["finished"] as? Bool) ?? false
                parsed.append(.inputTranscript(text, isFinal: finished))
            }
            if let outputTranscription = serverContent["outputTranscription"] as? [String: Any],
               let text = outputTranscription["text"] as? String, !text.isEmpty {
                let finished = (outputTranscription["finished"] as? Bool) ?? false
                parsed.append(.outputTranscript(text, isFinal: finished))
            }
            if let modelTurn = serverContent["modelTurn"] as? [String: Any],
               let parts = modelTurn["parts"] as? [[String: Any]] {
                let turnComplete = (serverContent["turnComplete"] as? Bool) ?? false
                for part in parts {
                    if let text = part["text"] as? String, !text.isEmpty {
                        parsed.append(.outputTranscript(text, isFinal: turnComplete))
                    }
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String,
                       let audio = Data(base64Encoded: b64) {
                        parsed.append(.audioOutputPCM(audio))
                    }
                }
            }
            if let turnComplete = serverContent["turnComplete"] as? Bool, turnComplete {
                parsed.append(.turnCompleted)
            }
        }

        if let cancellation = root["toolCallCancellation"] as? [String: Any],
           let ids = cancellation["ids"] as? [String], !ids.isEmpty {
            parsed.append(.interrupted)
        }

        if let toolCall = root["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            for call in calls {
                let id = (call["id"] as? String) ?? UUID().uuidString
                let name = (call["name"] as? String) ?? ""
                let argsObj = call["args"] ?? [:]
                let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                let argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"
                parsed.append(.toolCallRequested(RealtimeToolCall(id: id, name: name, argumentsJSON: argsJSON)))
            }
        }

        return parsed
    }

    private static func parseDurationSeconds(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("s") {
            return Double(trimmed.dropLast())
        }
        return Double(trimmed)
    }

    // MARK: - Internal Helpers

    private func buildWebSocketURL(apiKey: String) throws -> URL {
        let base = endpoint.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawString: String
        if let base, !base.isEmpty {
            let wsBase = base
                .replacingOccurrences(of: "https://", with: "wss://")
                .replacingOccurrences(of: "http://", with: "ws://")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            rawString = "\(wsBase)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(apiKey)"
        } else {
            rawString = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=\(apiKey)"
        }
        guard let url = URL(string: rawString) else {
            throw GeminiLiveError.invalidEndpointURL(rawString)
        }
        return url
    }

    public nonisolated func buildSetupPayloadJSON(systemInstruction: String, resumptionHandle: String? = nil) throws -> String {
        let modelPath = endpoint.model.hasPrefix("models/") ? endpoint.model : "models/\(endpoint.model)"
        var resumptionConfig: [String: Any] = [:]
        if let resumptionHandle, !resumptionHandle.isEmpty {
            resumptionConfig["handle"] = resumptionHandle
        }
        let payload: [String: Any] = [
            "setup": [
                "model": modelPath,
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                ],
                "sessionResumption": resumptionConfig,
                "inputAudioTranscription": [String: Any](),
                "outputAudioTranscription": [String: Any](),
                "systemInstruction": [
                    "parts": [["text": systemInstruction]],
                ],
                "tools": [
                    [
                        "functionDeclarations": Self.toolDeclarations(),
                    ],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public func buildSetupPayload(systemInstruction: String, resumptionHandle: String? = nil) -> [String: Any] {
        let modelPath = endpoint.model.hasPrefix("models/") ? endpoint.model : "models/\(endpoint.model)"
        var resumptionConfig: [String: Any] = [:]
        if let resumptionHandle, !resumptionHandle.isEmpty {
            resumptionConfig["handle"] = resumptionHandle
        }
        return [
            "setup": [
                "model": modelPath,
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                ],
                "sessionResumption": resumptionConfig,
                "inputAudioTranscription": [String: Any](),
                "outputAudioTranscription": [String: Any](),
                "systemInstruction": [
                    "parts": [["text": systemInstruction]],
                ],
                "tools": [
                    [
                        "functionDeclarations": Self.toolDeclarations(),
                    ],
                ],
            ],
        ]
    }

    private func sendJSON(_ object: [String: Any]) async throws {
        guard let webSocketTask else {
            throw GeminiLiveError.notConnected
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await webSocketTask.send(.string(text))
    }

    public static func defaultSystemInstruction(
        mode: OperatingMode,
        uiLanguage: ResolvedLanguage = .en,
        voicePreference: VoiceLanguagePreference = .followUI
    ) -> String {
        let modeNote = mode == .guide
            ? "Current mode is GUIDE: NEVER ask to click or type; use highlight_region and draw_arrow to visually guide the user."
            : "Current mode is ACT: use Fast Path atomic tools for single instant actions (click_point, scroll, open_app, type_text, key_combo, highlight_region), and use dispatch_task for complex multi-step workflows."
        let langNote = L10n.languageInstruction(uiLanguage: uiLanguage, voicePreference: voicePreference)
        return """
        You are SkyHarness, a concise real-time macOS desktop voice assistant seeing the user's live screen.
        All screen coordinates use normalized [0, 1000] where (0,0) is top-left and (1000,1000) is bottom-right.
        \(modeNote)
        \(langNote)
        When a high-risk action awaits confirmation and the user verbally confirms or cancels, immediately call confirm_pending_action.
        If the user redirects an active background task, call steer_task. Keep spoken responses brief and natural.
        """
    }

    public static func toolDeclarations() -> [[String: Any]] {
        [
            [
                "name": "highlight_region",
                "description": "Draw a visual highlight box with optional callout label on the user's screen in [0, 1000] coordinates.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "NUMBER"],
                        "y": ["type": "NUMBER"],
                        "width": ["type": "NUMBER"],
                        "height": ["type": "NUMBER"],
                        "label": ["type": "STRING"],
                    ],
                    "required": ["x", "y", "width", "height"],
                ],
            ],
            [
                "name": "draw_arrow",
                "description": "Draw a visual pointer arrow from (from_x, from_y) to target (to_x, to_y) in [0, 1000] coordinates.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "from_x": ["type": "NUMBER"],
                        "from_y": ["type": "NUMBER"],
                        "to_x": ["type": "NUMBER"],
                        "to_y": ["type": "NUMBER"],
                        "label": ["type": "STRING"],
                    ],
                    "required": ["from_x", "from_y", "to_x", "to_y"],
                ],
            ],
            [
                "name": "clear_annotations",
                "description": "Clear all on-screen visual highlights and arrows.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ],
            [
                "name": "click_point",
                "description": "Fast Path: click a visible UI element at normalized [0, 1000] coordinates.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "NUMBER"],
                        "y": ["type": "NUMBER"],
                        "button": ["type": "STRING", "description": "left, right, or middle"],
                        "click_count": ["type": "INTEGER"],
                        "target_hint": ["type": "STRING"],
                    ],
                    "required": ["x", "y"],
                ],
            ],
            [
                "name": "type_text",
                "description": "Fast Path: type or paste text into the currently focused field.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "text": ["type": "STRING"],
                        "target_hint": ["type": "STRING"],
                    ],
                    "required": ["text"],
                ],
            ],
            [
                "name": "key_combo",
                "description": "Fast Path: press a keyboard shortcut such as Cmd+C or Return.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "key": ["type": "STRING"],
                        "modifiers": [
                            "type": "ARRAY",
                            "items": ["type": "STRING"],
                        ],
                        "target_hint": ["type": "STRING"],
                    ],
                    "required": ["key"],
                ],
            ],
            [
                "name": "scroll",
                "description": "Fast Path: scroll vertically/horizontally at an optional screen coordinate.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "NUMBER"],
                        "y": ["type": "NUMBER"],
                        "delta_x": ["type": "INTEGER"],
                        "delta_y": ["type": "INTEGER"],
                    ],
                    "required": ["delta_y"],
                ],
            ],
            [
                "name": "open_app",
                "description": "Fast Path: launch or switch focus to a macOS application by name or bundle ID.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "name": ["type": "STRING"],
                    ],
                    "required": ["name"],
                ],
            ],
            [
                "name": "dispatch_task",
                "description": "Slow Path: delegate a multi-step desktop workflow to the asynchronous background Worker Agent.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "goal": ["type": "STRING"],
                    ],
                    "required": ["goal"],
                ],
            ],
            [
                "name": "steer_task",
                "description": "Send mid-task guidance or corrections to the running background Worker Agent.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "instruction": ["type": "STRING"],
                    ],
                    "required": ["instruction"],
                ],
            ],
            [
                "name": "cancel_task",
                "description": "Cancel the currently running background Worker task.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [String: Any](),
                ],
            ],
            [
                "name": "confirm_pending_action",
                "description": "Approve or deny a pending high-risk confirmation prompt after the user responds verbally.",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "approved": ["type": "BOOLEAN"],
                    ],
                    "required": ["approved"],
                ],
            ],
        ]
    }
}
