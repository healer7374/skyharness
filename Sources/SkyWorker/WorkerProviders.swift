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
            return "Provider HTTP \(code): \(WorkerRetryPolicy.extractReadableErrorMessage(from: body))"
        case .malformedModelJSON(let raw):
            return "Could not parse worker action JSON: \(raw.prefix(240))"
        }
    }
}

/// Pure, unit-testable retry & model fallback policy for Worker LLM calls.
public enum WorkerRetryPolicy {
    public static let defaultGeminiFallbackModels: [String] = [
        "gemini-3.5-flash-lite",
        "gemini-3.8-flash",
        "gemini-3.7-flash",
    ]

    public static func isTransientHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 429 || statusCode == 502 || statusCode == 503 || statusCode == 504
    }

    public static func shouldTryFallbackModel(forStatusCode statusCode: Int) -> Bool {
        statusCode == 404 || isTransientHTTPStatus(statusCode)
    }

    public static func shouldTryFallbackModel(for error: Error) -> Bool {
        if case let WorkerProviderError.httpError(code, _) = error {
            return shouldTryFallbackModel(forStatusCode: code)
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain,
           nsErr.code == NSURLErrorTimedOut || nsErr.code == NSURLErrorNetworkConnectionLost || nsErr.code == NSURLErrorCannotConnectToHost {
            return true
        }
        return false
    }

    /// Returns ordered unique candidate Gemini models to attempt for a request.
    /// Custom non-Google proxy baseURLs only attempt the explicitly configured model.
    public static func geminiCandidateModels(
        primary: String,
        baseURL: String?,
        fallbacks: [String] = defaultGeminiFallbackModels
    ) -> [String] {
        let trimmedPrimary = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrimary = trimmedPrimary.isEmpty ? "gemini-4-hydrogen" : trimmedPrimary
        let trimmedBase = (baseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isOfficialGoogle = trimmedBase.isEmpty || trimmedBase.contains("generativelanguage.googleapis.com")
        guard isOfficialGoogle else {
            return [effectivePrimary]
        }
        var ordered: [String] = [effectivePrimary]
        for candidate in fallbacks where !ordered.contains(candidate) {
            ordered.append(candidate)
        }
        return ordered
    }

    /// Extracts a concise single-line message from JSON provider error responses.
    public static func extractReadableErrorMessage(from rawBody: String) -> String {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errObj = root["error"] as? [String: Any],
               let msg = errObj["message"] as? String, !msg.isEmpty {
                return String(msg.prefix(200))
            }
            if let msg = root["message"] as? String, !msg.isEmpty {
                return String(msg.prefix(200))
            }
        }
        let singleLine = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(singleLine.prefix(200))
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
        if let desktopContext = observation.desktopContext, !desktopContext.isEmpty {
            lines.append("Desktop Context:\n\(desktopContext)")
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
        {"thought":"...","isCompleted":false,"summary":null,"action":<one of the actions below or null when isCompleted=true>}
        Rules:
        1. If the user's goal is a question about what is currently on the computer/screen, set "isCompleted": true, "action": null, and write a concise, natural spoken answer in "summary" (use Simplified Chinese when the goal is Chinese).
        2. If the user's request is incomplete or ambiguous (e.g. "帮我打开" without naming what to open), DO NOT guess or retry — immediately set "isCompleted": true, "action": null, and write a brief, polite spoken clarification question in "summary" (e.g. "你想打开哪个软件？可以直接说应用名称。").
        3. Once the requested action has visibly succeeded on screen, set "isCompleted": true, "action": null, and provide a short spoken confirmation in "summary".
        Supported action formats:
        - Launch app: {"openApp":{"nameOrBundleID":"抖音"}}
        - Click AX element: {"clickElement":{"elementID":"ax-1","fallbackPoint":{"x":500,"y":500},"targetHint":"..."}}
        - Click coordinate: {"click":{"point":{"x":500,"y":500},"button":"left","clickCount":1,"targetHint":"..."}}
        - Type text: {"typeText":{"text":"hello","useClipboard":true,"targetHint":"..."}}
        - Key combo: {"keyCombo":{"key":"return","modifiers":["command"],"targetHint":"..."}}
        - Scroll: {"scroll":{"point":{"x":500,"y":500},"deltaX":0,"deltaY":-240}}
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
        case .doubao:
            return OpenAICompatibleWorkerProvider(
                endpoint: config,
                credentialStore: credentialStore,
                credentialKind: .doubao,
                defaultBaseURL: ProviderEndpointConfig.defaultDoubaoArkBaseURL
            )
        case .anthropic:
            return AnthropicWorkerProvider(endpoint: config, credentialStore: credentialStore)
        case .openAICompatible:
            return OpenAICompatibleWorkerProvider(endpoint: config, credentialStore: credentialStore)
        }
    }

    /// Queries the configured Worker provider's `/models` endpoint (using Keychain or Env key)
    /// to list currently accessible models / endpoints (e.g., Volcengine Ark `ep-...` or Doubao Seed models).
    public static func discoverAvailableModels(
        config: ProviderEndpointConfig,
        credentialStore: CredentialStore = KeychainCredentialStore()
    ) async throws -> [String] {
        switch config.kind {
        case .gemini:
            guard let apiKey = credentialStore.apiKey(for: .gemini), !apiKey.isEmpty else {
                throw WorkerProviderError.missingAPIKey(.gemini)
            }
            let base = (config.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? config.baseURL!.trimmingCharacters(in: .whitespacesAndNewlines)
                : "https://generativelanguage.googleapis.com")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "\(base)/v1beta/models?key=\(apiKey)&pageSize=100") else {
                throw WorkerProviderError.invalidBaseURL(base)
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12.0
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = root["models"] as? [[String: Any]] else {
                return []
            }
            return models.compactMap { m -> String? in
                let methods = (m["supportedGenerationMethods"] as? [String]) ?? []
                guard methods.contains("generateContent"),
                      let raw = m["name"] as? String else { return nil }
                let name = raw.replacingOccurrences(of: "models/", with: "")
                if name.contains("tts") || name.contains("embedding") || name.contains("live") || name.contains("imagen") || name.contains("veo") {
                    return nil
                }
                return name
            }.sorted()

        case .doubao, .openAICompatible:
            let defaultBase = config.kind == .doubao
                ? ProviderEndpointConfig.defaultDoubaoArkBaseURL
                : "https://api.openai.com/v1"
            let base = (config.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? config.baseURL!.trimmingCharacters(in: .whitespacesAndNewlines)
                : defaultBase)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let apiKey = credentialStore.apiKey(for: config.kind)
            let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
            if !isLocal, (apiKey == nil || apiKey?.isEmpty == true) {
                throw WorkerProviderError.missingAPIKey(config.kind)
            }
            guard let url = URL(string: "\(base)/models") else {
                throw WorkerProviderError.invalidBaseURL("\(base)/models")
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12.0
            if let apiKey, !apiKey.isEmpty {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = root["data"] as? [[String: Any]] else {
                return []
            }
            let ids = list.compactMap { $0["id"] as? String }.filter { rawID in
                let l = rawID.lowercased()
                let excluded = ["embedding", "seedream", "seedance", "tts", "asr", "rerank", "whisper", "moderation", "audio"]
                return !excluded.contains { l.contains($0) }
            }
            // Rank custom ep- endpoints and multimodal Doubao Seed / UI-TARS / Vision chat models first.
            return ids.sorted { a, b in
                let score: (String) -> Int = { s in
                    let l = s.lowercased()
                    if l.hasPrefix("ep-") { return 0 }
                    if l.contains("seed-2-2") || l.contains("seed-2.2") { return 1 }
                    if l.contains("seed-2-1") || l.contains("seed-2.1") { return 2 }
                    if l.contains("seed-2-0") || l.contains("seed-2.0") { return 3 }
                    if l.contains("ui-tars") { return 4 }
                    if l.contains("vision") || l.contains("seed-1-6") { return 5 }
                    return 6
                }
                let sa = score(a), sb = score(b)
                return sa != sb ? sa < sb : a < b
            }

        case .anthropic:
            return ["claude-sonnet-4-20250514", "claude-3-7-sonnet-latest", "claude-3-5-haiku-latest"]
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
        let encodedBody = try JSONSerialization.data(withJSONObject: body)

        let candidates = WorkerRetryPolicy.geminiCandidateModels(
            primary: endpoint.model,
            baseURL: endpoint.baseURL
        )
        var lastError: Error?

        for (index, candidateModel) in candidates.enumerated() {
            let maxAttempts = (candidates.count == 1) ? 2 : 1
            for attempt in 1...maxAttempts {
                do {
                    var step = try await invokeGeminiModel(
                        candidateModel,
                        base: base,
                        apiKey: apiKey,
                        encodedBody: encodedBody,
                        timeoutSeconds: index == 0 ? 12.0 : 18.0
                    )
                    if index > 0 {
                        let note = "[Fallback: \(candidateModel)]"
                        step.thought = step.thought.isEmpty ? note : "\(note) \(step.thought)"
                    }
                    return step
                } catch {
                    lastError = error
                    if case let WorkerProviderError.httpError(code, _) = error {
                        if code == 401 || code == 403 {
                            throw error
                        }
                        if attempt < maxAttempts && (code == 503 || code == 502 || code == 504) {
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            continue
                        }
                    }
                    if WorkerRetryPolicy.shouldTryFallbackModel(for: error) {
                        break // Advance to next fallback model
                    }
                    throw error
                }
            }
        }

        throw lastError ?? WorkerProviderError.httpError(statusCode: 503, body: "All Gemini worker models are currently unavailable.")
    }

    private func invokeGeminiModel(
        _ modelName: String,
        base: String,
        apiKey: String,
        encodedBody: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> WorkerStepResult {
        let urlString = "\(base)/v1beta/models/\(modelName):generateContent?key=\(apiKey)"
        guard let url = URL(string: urlString) else {
            throw WorkerProviderError.invalidBaseURL(urlString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = encodedBody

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
        request.timeoutInterval = 30.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var lastData = Data()
        var lastResponse: URLResponse?
        var latencyMs = 0
        for attempt in 1...2 {
            let started = Date()
            let (data, response) = try await URLSession.shared.data(for: request)
            latencyMs = Int(Date().timeIntervalSince(started) * 1000)
            lastData = data
            lastResponse = response
            if let http = response as? HTTPURLResponse, WorkerRetryPolicy.isTransientHTTPStatus(http.statusCode), attempt < 2 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            break
        }

        if let http = lastResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WorkerProviderError.httpError(statusCode: http.statusCode, body: String(data: lastData, encoding: .utf8) ?? "")
        }

        guard let json = try JSONSerialization.jsonObject(with: lastData) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]],
              let text = blocks.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String else {
            throw WorkerProviderError.malformedModelJSON(String(data: lastData, encoding: .utf8) ?? "")
        }
        return try WorkerResponseParser.parseStep(from: text, latencyMs: latencyMs)
    }
}

// MARK: - 3. OpenAI-Compatible & Volcengine Ark (Doubao) Worker Adapter

public struct OpenAICompatibleWorkerProvider: WorkerModelProvider {
    public let endpoint: ProviderEndpointConfig
    private let credentialStore: CredentialStore
    private let credentialKind: ProviderKind
    private let defaultBaseURL: String

    public init(
        endpoint: ProviderEndpointConfig,
        credentialStore: CredentialStore = KeychainCredentialStore(),
        credentialKind: ProviderKind = .openAICompatible,
        defaultBaseURL: String = "https://api.openai.com/v1"
    ) {
        self.endpoint = endpoint
        self.credentialStore = credentialStore
        self.credentialKind = credentialKind
        self.defaultBaseURL = defaultBaseURL
    }

    public func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult {
        let base = (endpoint.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? endpoint.baseURL!.trimmingCharacters(in: .whitespacesAndNewlines)
            : defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let urlString = "\(base)/chat/completions"
        guard let url = URL(string: urlString) else {
            throw WorkerProviderError.invalidBaseURL(urlString)
        }

        // Local endpoints (e.g. Ollama / LM Studio) may not require a key.
        let apiKey = credentialStore.apiKey(for: credentialKind)
        let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
        if !isLocal, (apiKey == nil || apiKey?.isEmpty == true) {
            throw WorkerProviderError.missingAPIKey(credentialKind)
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

        let primary = endpoint.model.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates = [primary]
        var expandedDoubaoFallbacks = false
        var lastError: Error?
        var index = 0

        while index < candidates.count {
            let candidateModel = candidates[index]
            do {
                let (data, latencyMs) = try await postChatCompletion(
                    url: url,
                    apiKey: apiKey,
                    model: candidateModel,
                    contentParts: contentParts,
                    includeResponseFormat: true
                )
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let message = choices.first?["message"] as? [String: Any],
                      let text = message["content"] as? String else {
                    throw WorkerProviderError.malformedModelJSON(String(data: data, encoding: .utf8) ?? "")
                }
                var step = try WorkerResponseParser.parseStep(from: text, latencyMs: latencyMs)
                if index > 0 {
                    let note = "[Fallback: \(candidateModel)]"
                    step.thought = step.thought.isEmpty ? note : "\(note) \(step.thought)"
                }
                return step
            } catch let WorkerProviderError.httpError(code, body) {
                lastError = WorkerProviderError.httpError(statusCode: code, body: body)
                let unsupportedModel = (code == 400 && body.lowercased().contains("does not support this api"))
                if credentialKind == .doubao && (code == 404 || unsupportedModel) {
                    if !expandedDoubaoFallbacks {
                        expandedDoubaoFallbacks = true
                        let discovered = (try? await WorkerProviderFactory.discoverAvailableModels(
                            config: endpoint,
                            credentialStore: credentialStore
                        )) ?? []
                        for m in discovered where !candidates.contains(m) {
                            candidates.append(m)
                        }
                        for m in Self.knownDoubaoVisionFallbacks where !candidates.contains(m) {
                            candidates.append(m)
                        }
                    }
                    if index + 1 < candidates.count {
                        index += 1
                        continue
                    }
                    throw WorkerProviderError.httpError(
                        statusCode: code,
                        body: "模型「\(endpoint.model)」未在当前火山方舟账号开通或不支持对话接口。请前往「模型与设置」点击「检测当前 Key 可用模型」选用豆包 Seed 模型，或填入推理接入点 ep-xxxx。"
                    )
                }
                throw WorkerProviderError.httpError(statusCode: code, body: body)
            } catch {
                throw error
            }
        }

        throw lastError ?? WorkerProviderError.httpError(statusCode: 404, body: "No accessible model found.")
    }

    private static let knownDoubaoVisionFallbacks: [String] = [
        "doubao-seed-2-2-turbo-261215",
        "doubao-seed-2-1-pro-260915",
        "doubao-seed-2-1-lite-260915",
        "doubao-seed-2-0-pro-260215",
        "doubao-seed-2-0-lite-260428",
        "doubao-seed-1-6-vision-250815",
        "doubao-seed-1-6-251015",
        "doubao-1-5-thinking-vision-pro-250428",
        "doubao-1-5-ui-tars-250428",
    ]

    private func postChatCompletion(
        url: URL,
        apiKey: String?,
        model: String,
        contentParts: [[String: Any]],
        includeResponseFormat: Bool,
        disableDoubaoThinking: Bool = true
    ) async throws -> (Data, Int) {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "user", "content": contentParts],
            ],
        ]
        if includeResponseFormat {
            body["response_format"] = ["type": "json_object"]
        }
        // Doubao Seed 1.6/2.x models default to deep thinking (30s+); disable thinking for low-latency GUI steps.
        if credentialKind == .doubao && disableDoubaoThinking && model.lowercased().contains("seed") {
            body["thinking"] = ["type": "disabled"]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var lastData = Data()
        var lastResponse: URLResponse?
        var latencyMs = 0
        for attempt in 1...2 {
            let started = Date()
            let (data, response) = try await URLSession.shared.data(for: request)
            latencyMs = Int(Date().timeIntervalSince(started) * 1000)
            lastData = data
            lastResponse = response
            if let http = response as? HTTPURLResponse, WorkerRetryPolicy.isTransientHTTPStatus(http.statusCode), attempt < 2 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            break
        }

        if let http = lastResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let bodyText = String(data: lastData, encoding: .utf8) ?? ""
            let lowerBody = bodyText.lowercased()
            if http.statusCode == 400 && disableDoubaoThinking && lowerBody.contains("thinking") {
                return try await postChatCompletion(
                    url: url,
                    apiKey: apiKey,
                    model: model,
                    contentParts: contentParts,
                    includeResponseFormat: includeResponseFormat,
                    disableDoubaoThinking: false
                )
            }
            // Some vision / GUI models (e.g. Doubao UI-TARS, Qwen-VL, Ollama) reject response_format=json_object.
            if http.statusCode == 400 && includeResponseFormat &&
                (lowerBody.contains("response_format") || lowerBody.contains("json_object")) {
                return try await postChatCompletion(
                    url: url,
                    apiKey: apiKey,
                    model: model,
                    contentParts: contentParts,
                    includeResponseFormat: false,
                    disableDoubaoThinking: disableDoubaoThinking
                )
            }
            throw WorkerProviderError.httpError(statusCode: http.statusCode, body: bodyText)
        }
        return (lastData, latencyMs)
    }
}
