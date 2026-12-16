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

/// Front-end `RealtimeSessionProvider` backed by the Google Gemini Live Bidi WebSocket API.
/// Supports real-time 16kHz PCM audio upload, throttled JPEG screen frames, 24kHz PCM audio
/// responses, live input/output transcripts, barge-in interruption, and Fast/Slow tool calls.
public actor GeminiLiveClient: RealtimeSessionProvider {
    public nonisolated let providerKind: ProviderKind = .gemini
    public nonisolated let events: AsyncStream<RealtimeSessionEvent>

    private let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore
    private let continuation: AsyncStream<RealtimeSessionEvent>.Continuation
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    public init(
        endpoint: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-2.5-flash-native-audio-preview"
        ),
        credentialStore: CredentialStore = KeychainCredentialStore()
    ) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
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

        let url = try buildWebSocketURL(apiKey: apiKey)
        let session = URLSession(configuration: .default)
        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()

        let setupPayload = buildSetupPayload(systemInstruction: systemInstruction)
        try await sendJSON(setupPayload)

        continuation.yield(.connected)
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    public func disconnect() async {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        continuation.yield(.disconnected(reason: "Client disconnected"))
    }

    public func sendAudioPCM(_ pcm16Data: Data) async throws {
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "audio/pcm;rate=16000",
                        "data": pcm16Data.base64EncodedString(),
                    ],
                ],
            ],
        ]
        try await sendJSON(payload)
    }

    public func sendVideoFrameJPEG(_ jpegData: Data) async throws {
        let payload: [String: Any] = [
            "realtimeInput": [
                "mediaChunks": [
                    [
                        "mimeType": "image/jpeg",
                        "data": jpegData.base64EncodedString(),
                    ],
                ],
            ],
        ]
        try await sendJSON(payload)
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

    // MARK: - Testable Protocol Parser

    /// Pure parser decoding a Gemini Live Bidi WebSocket JSON frame into `RealtimeSessionEvent`s.
    public static func parseServerMessage(_ data: Data) -> [RealtimeSessionEvent] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var parsed: [RealtimeSessionEvent] = []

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

    private func buildSetupPayload(systemInstruction: String) -> [String: Any] {
        let modelPath = endpoint.model.hasPrefix("models/") ? endpoint.model : "models/\(endpoint.model)"
        return [
            "setup": [
                "model": modelPath,
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                ],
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

    private func receiveLoop() async {
        guard let webSocketTask else { return }
        while !Task.isCancelled {
            do {
                let message = try await webSocketTask.receive()
                let data: Data?
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                if let data {
                    for event in Self.parseServerMessage(data) {
                        continuation.yield(event)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    continuation.yield(.error(error.localizedDescription))
                    continuation.yield(.disconnected(reason: error.localizedDescription))
                }
                break
            }
        }
    }

    public static func defaultSystemInstruction(mode: OperatingMode) -> String {
        let modeNote = mode == .guide
            ? "Current mode is GUIDE: NEVER ask to click or type; use highlight_region and draw_arrow to visually guide the user."
            : "Current mode is ACT: use Fast Path atomic tools for single instant actions (click_point, scroll, open_app, type_text, key_combo, highlight_region), and use dispatch_task for complex multi-step workflows."
        return """
        You are SkyHarness, a concise real-time macOS desktop voice assistant seeing the user's live screen.
        All screen coordinates use normalized [0, 1000] where (0,0) is top-left and (1000,1000) is bottom-right.
        \(modeNote)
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
