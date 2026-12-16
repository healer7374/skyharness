import Foundation
import Security

public enum ProviderKind: String, Codable, Sendable, CaseIterable {
    case gemini
    case anthropic
    case openAICompatible

    public var displayName: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .anthropic: return "Anthropic Claude"
        case .openAICompatible: return "OpenAI-Compatible"
        }
    }

    public var environmentVariableName: String {
        switch self {
        case .gemini: return "GEMINI_API_KEY"
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .openAICompatible: return "OPENAI_API_KEY"
        }
    }
}

public struct ProviderEndpointConfig: Codable, Sendable, Equatable {
    public var kind: ProviderKind
    /// Optional custom Base URL (supports gateways, OpenRouter, or local Ollama/LM Studio).
    public var baseURL: String?
    public var model: String

    public init(kind: ProviderKind, baseURL: String? = nil, model: String) {
        self.kind = kind
        self.baseURL = baseURL
        self.model = model
    }
}

public struct PrivacyConfig: Codable, Sendable, Equatable {
    public static let defaultExcludedBundleIDs: [String] = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
    ]

    public var excludedBundleIDs: [String]
    public var captureScope: CaptureScope

    public init(
        excludedBundleIDs: [String] = Self.defaultExcludedBundleIDs,
        captureScope: CaptureScope = .activeDisplay
    ) {
        self.excludedBundleIDs = excludedBundleIDs
        self.captureScope = captureScope
    }
}

public struct SkyConfiguration: Codable, Sendable, Equatable {
    public var appLanguage: AppLanguage
    public var voiceLanguagePreference: VoiceLanguagePreference
    public var operatingMode: OperatingMode
    public var voiceTriggerMode: VoiceTriggerMode
    public var audioMonitoringMode: AudioMonitoringMode
    public var dryRun: Bool
    public var liveProvider: ProviderEndpointConfig
    public var workerProvider: ProviderEndpointConfig
    public var privacy: PrivacyConfig
    public var traceEnabled: Bool
    public var doubleEscIntervalMs: Int
    public var takeoverMoveThresholdPt: Double
    public var frameDiffThreshold: Double
    public var idleHeartbeatSeconds: Double

    public init(
        appLanguage: AppLanguage = .system,
        voiceLanguagePreference: VoiceLanguagePreference = .followUI,
        operatingMode: OperatingMode = .guide,
        voiceTriggerMode: VoiceTriggerMode = .toggleSession,
        audioMonitoringMode: AudioMonitoringMode = .speaker,
        dryRun: Bool = false,
        liveProvider: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-4-live"
        ),
        workerProvider: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-4-hydrogen"
        ),
        privacy: PrivacyConfig = PrivacyConfig(),
        traceEnabled: Bool = true,
        doubleEscIntervalMs: Int = 450,
        takeoverMoveThresholdPt: Double = 48.0,
        frameDiffThreshold: Double = 6.0,
        idleHeartbeatSeconds: Double = 5.0
    ) {
        self.appLanguage = appLanguage
        self.voiceLanguagePreference = voiceLanguagePreference
        self.operatingMode = operatingMode
        self.voiceTriggerMode = voiceTriggerMode
        self.audioMonitoringMode = audioMonitoringMode
        self.dryRun = dryRun
        self.liveProvider = liveProvider
        self.workerProvider = workerProvider
        self.privacy = privacy
        self.traceEnabled = traceEnabled
        self.doubleEscIntervalMs = doubleEscIntervalMs
        self.takeoverMoveThresholdPt = takeoverMoveThresholdPt
        self.frameDiffThreshold = frameDiffThreshold
        self.idleHeartbeatSeconds = idleHeartbeatSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SkyConfiguration()
        self.appLanguage = try c.decodeIfPresent(AppLanguage.self, forKey: .appLanguage) ?? d.appLanguage
        self.voiceLanguagePreference = try c.decodeIfPresent(VoiceLanguagePreference.self, forKey: .voiceLanguagePreference) ?? d.voiceLanguagePreference
        self.operatingMode = try c.decodeIfPresent(OperatingMode.self, forKey: .operatingMode) ?? d.operatingMode
        self.voiceTriggerMode = try c.decodeIfPresent(VoiceTriggerMode.self, forKey: .voiceTriggerMode) ?? d.voiceTriggerMode
        self.audioMonitoringMode = try c.decodeIfPresent(AudioMonitoringMode.self, forKey: .audioMonitoringMode) ?? d.audioMonitoringMode
        self.dryRun = try c.decodeIfPresent(Bool.self, forKey: .dryRun) ?? d.dryRun
        self.liveProvider = try c.decodeIfPresent(ProviderEndpointConfig.self, forKey: .liveProvider) ?? d.liveProvider
        self.workerProvider = try c.decodeIfPresent(ProviderEndpointConfig.self, forKey: .workerProvider) ?? d.workerProvider
        self.privacy = try c.decodeIfPresent(PrivacyConfig.self, forKey: .privacy) ?? d.privacy
        self.traceEnabled = try c.decodeIfPresent(Bool.self, forKey: .traceEnabled) ?? d.traceEnabled
        self.doubleEscIntervalMs = try c.decodeIfPresent(Int.self, forKey: .doubleEscIntervalMs) ?? d.doubleEscIntervalMs
        self.takeoverMoveThresholdPt = try c.decodeIfPresent(Double.self, forKey: .takeoverMoveThresholdPt) ?? d.takeoverMoveThresholdPt
        self.frameDiffThreshold = try c.decodeIfPresent(Double.self, forKey: .frameDiffThreshold) ?? d.frameDiffThreshold
        self.idleHeartbeatSeconds = try c.decodeIfPresent(Double.self, forKey: .idleHeartbeatSeconds) ?? d.idleHeartbeatSeconds
    }
}

/// Persists non-secret `SkyConfiguration` settings as JSON in Application Support
/// (`~/Library/Application Support/SkyHarness/config.json`). API keys remain exclusively in Keychain.
public struct ConfigurationStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = ConfigurationStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("SkyHarness", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public func load() -> SkyConfiguration {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(SkyConfiguration.self, from: data) else {
            return SkyConfiguration()
        }
        return decoded
    }

    public func save(_ config: SkyConfiguration) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: fileURL, options: .atomic)
    }

    public func reset() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

public protocol CredentialStore: Sendable {
    func apiKey(for provider: ProviderKind) -> String?
    func saveAPIKey(_ key: String, for provider: ProviderKind) throws
    func deleteAPIKey(for provider: ProviderKind) throws
}

public enum CredentialStoreError: Error, LocalizedError, Sendable {
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            return "macOS Keychain operation failed with status \(status)."
        }
    }
}

/// Resolves API keys from environment variables first (for CLI/Harness workflows),
/// falling back to macOS Keychain storage (`com.skyharness.credentials`).
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    private let environment: [String: String]

    public init(
        service: String = "com.skyharness.credentials",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.service = service
        self.environment = environment
    }

    public func apiKey(for provider: ProviderKind) -> String? {
        if let envValue = environment[provider.environmentVariableName],
           !envValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return envValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return readFromKeychain(account: provider.rawValue)
    }

    public func saveAPIKey(_ key: String, for provider: ProviderKind) throws {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CredentialStoreError.keychainFailure(status)
        }
    }

    public func deleteAPIKey(for provider: ProviderKind) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychainFailure(status)
        }
    }

    private func readFromKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
