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
    public var operatingMode: OperatingMode
    public var voiceTriggerMode: VoiceTriggerMode
    public var dryRun: Bool
    public var liveProvider: ProviderEndpointConfig
    public var workerProvider: ProviderEndpointConfig
    public var privacy: PrivacyConfig
    public var traceEnabled: Bool
    public var doubleEscIntervalMs: Int
    public var takeoverMoveThresholdPt: Double

    public init(
        operatingMode: OperatingMode = .guide,
        voiceTriggerMode: VoiceTriggerMode = .toggleSession,
        dryRun: Bool = false,
        liveProvider: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-2.5-flash-native-audio-preview"
        ),
        workerProvider: ProviderEndpointConfig = ProviderEndpointConfig(
            kind: .gemini,
            baseURL: nil,
            model: "gemini-2.5-pro"
        ),
        privacy: PrivacyConfig = PrivacyConfig(),
        traceEnabled: Bool = true,
        doubleEscIntervalMs: Int = 450,
        takeoverMoveThresholdPt: Double = 48.0
    ) {
        self.operatingMode = operatingMode
        self.voiceTriggerMode = voiceTriggerMode
        self.dryRun = dryRun
        self.liveProvider = liveProvider
        self.workerProvider = workerProvider
        self.privacy = privacy
        self.traceEnabled = traceEnabled
        self.doubleEscIntervalMs = doubleEscIntervalMs
        self.takeoverMoveThresholdPt = takeoverMoveThresholdPt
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
