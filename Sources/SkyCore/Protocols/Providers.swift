import Foundation

// MARK: - Realtime Front-End Protocol (Fast Path)

public struct RealtimeToolCall: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

public struct RealtimeToolResponse: Codable, Sendable, Equatable {
    public var callID: String
    public var name: String
    public var outputJSON: String
    public var isError: Bool

    public init(callID: String, name: String, outputJSON: String, isError: Bool = false) {
        self.callID = callID
        self.name = name
        self.outputJSON = outputJSON
        self.isError = isError
    }
}

public enum RealtimeSessionEvent: Sendable {
    case connected
    case reconnecting(attempt: Int, delaySeconds: Double)
    case sessionResumptionHandleUpdated(String)
    case serverGoAway(timeLeftSeconds: Double?)
    case audioOutputPCM(Data)
    case inputTranscript(String, isFinal: Bool)
    case outputTranscript(String, isFinal: Bool)
    case turnCompleted
    case toolCallRequested(RealtimeToolCall)
    case interrupted
    case disconnected(reason: String?)
    case error(String)
}

public protocol RealtimeSessionProvider: Sendable {
    var providerKind: ProviderKind { get }
    var supportsNativeVision: Bool { get }
    var events: AsyncStream<RealtimeSessionEvent> { get }

    func connect(systemInstruction: String) async throws
    func disconnect() async
    func sendAudioPCM(_ pcm16Data: Data) async throws
    func sendVideoFrameJPEG(_ jpegData: Data) async throws
    func sendActivitySignal(active: Bool) async throws
    func sendTextTurn(_ text: String) async throws
    func speakAssistantText(_ text: String) async throws
    func updateSystemContext(_ instruction: String) async
    func sendToolResponse(_ response: RealtimeToolResponse) async throws
}

public extension RealtimeSessionProvider {
    var supportsNativeVision: Bool { true }
    func sendActivitySignal(active: Bool) async throws {}
    func speakAssistantText(_ text: String) async throws {
        try await sendTextTurn("[Background Worker Update] \(text)")
    }
    func updateSystemContext(_ instruction: String) async {}
}

// MARK: - Worker Back-End Protocol (Slow Path)

public struct WorkerObservation: Sendable {
    public var goal: String
    public var stepIndex: Int
    public var screenshotJPEG: Data?
    public var displayGeometry: DisplayGeometry
    public var axSnapshot: AXWindowSnapshot?
    public var desktopContext: String?
    public var previousSteps: [String]
    public var steeringNotes: [String]

    public init(
        goal: String,
        stepIndex: Int,
        screenshotJPEG: Data?,
        displayGeometry: DisplayGeometry,
        axSnapshot: AXWindowSnapshot?,
        desktopContext: String? = nil,
        previousSteps: [String] = [],
        steeringNotes: [String] = []
    ) {
        self.goal = goal
        self.stepIndex = stepIndex
        self.screenshotJPEG = screenshotJPEG
        self.displayGeometry = displayGeometry
        self.axSnapshot = axSnapshot
        self.desktopContext = desktopContext
        self.previousSteps = previousSteps
        self.steeringNotes = steeringNotes
    }
}

public struct WorkerStepResult: Codable, Sendable, Equatable {
    public var thought: String
    public var action: ControlAction?
    public var isCompleted: Bool
    public var summary: String?
    public var latencyMs: Int

    public init(
        thought: String,
        action: ControlAction? = nil,
        isCompleted: Bool = false,
        summary: String? = nil,
        latencyMs: Int = 0
    ) {
        self.thought = thought
        self.action = action
        self.isCompleted = isCompleted
        self.summary = summary
        self.latencyMs = latencyMs
    }
}

public protocol WorkerModelProvider: Sendable {
    var endpoint: ProviderEndpointConfig { get }
    func planNextStep(observation: WorkerObservation) async throws -> WorkerStepResult
}

// MARK: - Extensible Tool Plugin Protocol (Reserved for MCP / AppleScript / Custom Tools)

public struct ToolDescriptor: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var parametersJSONSchema: String
    public var isMutating: Bool

    public init(
        name: String,
        description: String,
        parametersJSONSchema: String,
        isMutating: Bool
    ) {
        self.name = name
        self.description = description
        self.parametersJSONSchema = parametersJSONSchema
        self.isMutating = isMutating
    }
}

public protocol ToolProvider: Sendable {
    var providerID: String { get }
    func availableTools() async -> [ToolDescriptor]
    func invoke(toolName: String, argumentsJSON: String) async throws -> String
}
