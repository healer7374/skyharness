import Foundation
import SkyCore

public enum WorkerProviderError: Error, LocalizedError, Sendable {
    case missingAPIKey(ProviderKind)
    case invalidBaseURL(String)
    case httpError(statusCode: Int, body: String)
    case malformedModelJSON(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let kind):
            return "Missing API key for \(kind.displayName). Set \(kind.environmentVariableName) or save in Settings."
        case .invalidBaseURL(let raw):
            return "Invalid provider base URL: \(raw)"
        case .httpError(let code, let body):
            return "Provider HTTP error \(code): \(body.prefix(240))"
        case .malformedModelJSON(let raw):
            return "Could not parse worker action JSON: \(raw.prefix(240))"
        }
    }
}

/// Parses structured JSON responses emitted by Gemini, Anthropic Claude, or OpenAI-Compatible backends.
public enum WorkerResponseParser {
    private struct WireStep: Decodable {
        var thought: String?
        var isCompleted: Bool?
        var summary: String?
        var action: ControlAction?
    }

    public static func parseStep(from rawText: String, latencyMs: Int) throws -> WorkerStepResult {
        let cleaned = extractJSONObject(from: rawText)
        guard let data = cleaned.data(using: .utf8) else {
            throw WorkerProviderError.malformedModelJSON(rawText)
        }
        do {
            let wire = try JSONDecoder().decode(WireStep.self, from: data)
            return WorkerStepResult(
                thought: wire.thought ?? "",
                action: wire.action,
                isCompleted: wire.isCompleted ?? false,
                summary: wire.summary,
                latencyMs: latencyMs
            )
        } catch {
            throw WorkerProviderError.malformedModelJSON(rawText)
        }
    }

    /// Strips markdown code fences (```json ... ```) if a model wraps its JSON payload.
    public static func extractJSONObject(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}") {
            return String(trimmed[start...end])
        }
        return trimmed
    }

    public static func buildUserPrompt(for observation: WorkerObservation) -> String {
        var lines: [String] = [
            "Goal: \(observation.goal)",
            "Step: \(observation.stepIndex)",
            "Display: \(Int(observation.displayGeometry.globalFrame.width))x\(Int(observation.displayGeometry.globalFrame.height)) (coordinates normalized 0..1000)",
        ]
        if !observation.previousSteps.isEmpty {
            lines.append("Previous steps:\n" + observation.previousSteps.joined(separator: "\n"))
        }
        if !observation.steeringNotes.isEmpty {
            lines.append("User mid-task steering:\n" + observation.steeringNotes.joined(separator: "\n"))
        }
        if let ax = observation.axSnapshot {
            lines.append("Frontmost App: \(ax.appName) (\(ax.windowTitle ?? "Untitled")), AX nodes: \(ax.totalNodeCount)")
            if let root = ax.root {
                let interactive = root.flattened()
                    .filter { !$0.isSecureTextField && ($0.frame != nil) && ($0.title != nil || $0.descriptionText != nil || !$0.actions.isEmpty) }
                    .prefix(40)
                    .map { node -> String in
                        let rectDesc = node.frame.map { "(\(Int($0.x)),\(Int($0.y)),\(Int($0.width))x\(Int($0.height)))" } ?? ""
                        return "- [\(node.id)] \(node.role) \"\(node.searchableLabel)\" \(rectDesc)"
                    }
                if !interactive.isEmpty {
                    lines.append("Interactive AX elements:\n" + interactive.joined(separator: "\n"))
                }
            }
        }
        lines.append("""
        Respond ONLY with valid JSON matching:
        {"thought":"...","isCompleted":false,"summary":null,"action":{"clickElement":{"elementID":"ax-1","fallbackPoint":{"x":500,"y":500},"targetHint":"..."}}}
        """)
        return lines.joined(separator: "\n\n")
    }
}

public enum WorkerProviderFactory {
    public static func makeProvider(
        config: ProviderEndpointConfig,
        credentialStore: CredentialStore = KeychainCredentialStore()
    ) -> any WorkerModelProvider {
        switch config.kind {
        case .gemini:
            return GeminiWorkerProvider(endpoint: config, credentialStore: credentialStore)
        case .anthropic:
            return AnthropicWorkerProvider(endpoint: config, credentialStore: credentialStore)
        case .openAICompatible:
            return OpenAICompatibleWorkerProvider(endpoint: config, credentialStore: credentialStore)
        }
    }
}

// MARK: - 1. Gemini Worker Adapter

public struct GeminiWorkerProvider: WorkerModelProvider {
    public let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore

    public init(endpoint: ProviderEndpointConfig, credentialStore: CredentialStore = KeychainCredentialStore()) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
    }

    public func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        guard let apiKey = credentialStore.apiKey(for: .gemini), !apiKey.isEmpty else {
            throw WorkerProviderError.missingAPIKey(.gemini)
        }
        let base = (endpoint.baseURL?.isEmpty == false ? endpoint.baseURL! : "https://generativelanguage.googleapis.com")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlString = "\(base)/v1beta/models/\(endpoint.model):generateContent?key=\(apiKey)"
        guard let url = URL(string: urlString) else {
            throw WorkerProviderError.invalidBaseURL(urlString)
        }

        var parts: [[String: Any]] = [
            ["text": WorkerResponseParser.buildUserPrompt(for: observation)],
        ]
        if let jpeg = observation.screenshotJPEG {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ])
        }

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": ["responseMimeType": "application/json"],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let outParts = content["parts"] as? [[String: Any]],
              let text = outParts.first?["text"] as? String else {
            throw WorkerProviderError.malformedModelJSON(String(data: data, encoding: .utf8) ?? "")
        }
        return try WorkerResponseParser.parseStep(from: text, latencyMs: latencyMs)
    }
}

// MARK: - 2. Anthropic Claude Worker Adapter

public struct AnthropicWorkerProvider: WorkerModelProvider {
    public let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore

    public init(endpoint: ProviderEndpointConfig, credentialStore: CredentialStore = KeychainCredentialStore()) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
    }

    public func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        guard let apiKey = credentialStore.apiKey(for: .anthropic), !apiKey.isEmpty else {
            throw WorkerProviderError.missingAPIKey(.anthropic)
        }
        let base = (endpoint.baseURL?.isEmpty == false ? endpoint.baseURL! : "https://api.anthropic.com")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlString = "\(base)/v1/messages"
        guard let url = URL(string: urlString) else {
            throw WorkerProviderError.invalidBaseURL(urlString)
        }

        var contentBlocks: [[String: Any]] = []
        if let jpeg = observation.screenshotJPEG {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ])
        }
        contentBlocks.append([
            "type": "text",
            "text": WorkerResponseParser.buildUserPrompt(for: observation),
        ])

        let body: [String: Any] = [
            "model": endpoint.model,
            "max_tokens": 1024,
            "messages": [
                ["role": "user", "content": contentBlocks],
            ],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]],
              let text = blocks.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String else {
            throw WorkerProviderError.malformedModelJSON(String(data: data, encoding: .utf8) ?? "")
        }
        return try WorkerResponseParser.parseStep(from: text, latencyMs: latencyMs)
    }
}

// MARK: - 3. OpenAI-Compatible Worker Adapter (OpenAI / OpenRouter / Ollama / Gateways)

public struct OpenAICompatibleWorkerProvider: WorkerModelProvider {
    public let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore

    public init(endpoint: ProviderEndpointConfig, credentialStore: CredentialStore = KeychainCredentialStore()) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
    }

    public func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        let base = (endpoint.baseURL?.isEmpty == false ? endpoint.baseURL! : "https://api.openai.com/v1")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlString = "\(base)/chat/completions"
        guard let url = URL(string: urlString) else {
            throw WorkerProviderError.invalidBaseURL(urlString)
        }

        // Local endpoints (e.g. Ollama / LM Studio) may not require a key.
        let apiKey = credentialStore.apiKey(for: .openAICompatible)
        let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
        if !isLocal, (apiKey == nil || apiKey?.isEmpty == true) {
            throw WorkerProviderError.missingAPIKey(.openAICompatible)
        }

        var contentParts: [[String: Any]] = [
            ["type": "text", "text": WorkerResponseParser.buildUserPrompt(for: observation)],
        ]
        if let jpeg = observation.screenshotJPEG {
            contentParts.append([
                "type": "image_url",
                "image_url": [
                    "url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
                ],
            ])
        }

        let body: [String: Any] = [
            "model": endpoint.model,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "user", "content": contentParts],
            ],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let latencyMs = Int(Date().timeIntervalSince(started) * 1000)

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw WorkerProviderError.malformedModelJSON(String(data: data, encoding: .utf8) ?? "")
        }
        return try WorkerResponseParser.parseStep(from: text, latencyMs: latencyMs)
    }
}
