import Foundation
import SkyControl
import SkyCore
import SkyTrace
import SkyVision

public struct WorkerProgressUpdate: Sendable, Equatable {
    public var state: TaskRunState
    public var stepIndex: Int
    public var message: String

    public init(state: TaskRunState, stepIndex: Int, message: String) {
        self.state = state
        self.stepIndex = stepIndex
        self.message = message
    }
}

public struct WorkerSnapshotBundle: Sendable {
    public var screenshotJPEG: Data?
    public var axSnapshot: AXWindowSnapshot?
    public var displayGeometry: DisplayGeometry
    public var desktopContext: String?

    public init(
        screenshotJPEG: Data?,
        axSnapshot: AXWindowSnapshot?,
        displayGeometry: DisplayGeometry,
        desktopContext: String? = nil
    ) {
        self.screenshotJPEG = screenshotJPEG
        self.axSnapshot = axSnapshot
        self.displayGeometry = displayGeometry
        self.desktopContext = desktopContext
    }
}

public enum WorkerTaskOutcome: Sendable, Equatable {
    case completed(summary: String, stepsExecuted: Int)
    case cancelled(stepsExecuted: Int)
    case reachedMaxSteps(stepsExecuted: Int)
    case failed(reason: String, stepsExecuted: Int)
}

/// Dependency container injected into `WorkerTaskRunner` so live macOS execution and
/// deterministic unit tests run through the exact same `Observe -> Safety -> Act -> Verify` loop.
public struct WorkerEnvironment: Sendable {
    public var observe: @Sendable () async throws -> WorkerSnapshotBundle
    public var safetyContext: @Sendable (_ targetElement: AXElementNode?, _ intent: String) async -> SafetyEvaluationContext
    public var requestConfirmation: @Sendable (_ action: ControlAction, _ reason: String, _ category: HighRiskCategory) async -> Bool
    public var showAnnotation: @Sendable (AnnotationItem) async -> Void
    public var executeAction: @Sendable (ControlAction, DisplayGeometry, AXWindowSnapshot?) async throws -> Void
    public var onProgress: @Sendable (WorkerProgressUpdate) async -> Void
    public var traceRecorder: TraceRecorder?

    public init(
        observe: @escaping @Sendable () async throws -> WorkerSnapshotBundle,
        safetyContext: @escaping @Sendable (_ targetElement: AXElementNode?, _ intent: String) async -> SafetyEvaluationContext,
        requestConfirmation: @escaping @Sendable (_ action: ControlAction, _ reason: String, _ category: HighRiskCategory) async -> Bool,
        showAnnotation: @escaping @Sendable (AnnotationItem) async -> Void,
        executeAction: @escaping @Sendable (ControlAction, DisplayGeometry, AXWindowSnapshot?) async throws -> Void,
        onProgress: @escaping @Sendable (WorkerProgressUpdate) async -> Void,
        traceRecorder: TraceRecorder? = nil
    ) {
        self.observe = observe
        self.safetyContext = safetyContext
        self.requestConfirmation = requestConfirmation
        self.showAnnotation = showAnnotation
        self.executeAction = executeAction
        self.onProgress = onProgress
        self.traceRecorder = traceRecorder
    }
}

/// Asynchronous multi-step Worker loop (`Observe -> Safety -> Act -> Verify`) supporting
/// live voice steering injection, confirmation gates, and emergency cancellation.
public actor WorkerTaskRunner {
    private let safetyPolicy: SafetyPolicyEngine
    private var steeringQueue: [String] = []
    private var isCancelled = false

    public init(safetyPolicy: SafetyPolicyEngine = SafetyPolicyEngine()) {
        self.safetyPolicy = safetyPolicy
    }

    public func steer(_ instruction: String) {
        steeringQueue.append(instruction)
    }

    public func cancel() {
        isCancelled = true
    }

    public func reset() {
        steeringQueue.removeAll()
        isCancelled = false
    }

    public func drainSteeringNotes() -> [String] {
        let notes = steeringQueue
        steeringQueue.removeAll()
        return notes
    }

    public func evaluateStepSafety(
        _ step: WorkerStepResult,
        context: SafetyEvaluationContext
    ) -> SafetyDecision {
        guard let action = step.action else {
            return .allow
        }
        return safetyPolicy.evaluate(action: action, context: context)
    }

    public func isTaskCancelled() -> Bool {
        isCancelled
    }

    /// Runs a multi-step desktop workflow until completion, cancellation, error, or `maxSteps`.
    public func runTask(
        goal: String,
        provider: any WorkerModelProvider,
        maxSteps: Int = 10,
        environment: WorkerEnvironment
    ) async -> WorkerTaskOutcome {
        reset()
        var previousSteps: [String] = []
        var stepsExecuted = 0

        await environment.onProgress(
            WorkerProgressUpdate(state: .running, stepIndex: 0, message: "Started task: \(goal)")
        )

        for stepIndex in 1...max(1, maxSteps) {
            if isCancelled || Task.isCancelled {
                await environment.onProgress(
                    WorkerProgressUpdate(state: .cancelled, stepIndex: stepIndex, message: "Task cancelled")
                )
                return .cancelled(stepsExecuted: stepsExecuted)
            }

            do {
                let snapshot = try await environment.observe()
                let steering = drainSteeringNotes()
                let observation = WorkerObservation(
                    goal: goal,
                    stepIndex: stepIndex,
                    screenshotJPEG: snapshot.screenshotJPEG,
                    displayGeometry: snapshot.displayGeometry,
                    axSnapshot: snapshot.axSnapshot,
                    desktopContext: snapshot.desktopContext,
                    previousSteps: previousSteps,
                    steeringNotes: steering
                )

                let step = try await provider.planNextStep(observation: observation)
                _ = try? await environment.traceRecorder?.record(
                    kind: .workerStep,
                    summary: "Step \(stepIndex): \(step.thought)",
                    latencyMs: step.latencyMs
                )

                if step.isCompleted || step.action == nil {
                    let rawSummary = (step.summary?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (step.thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "任务已完成。" : step.thought)
                    await environment.onProgress(
                        WorkerProgressUpdate(state: .completed, stepIndex: stepIndex, message: rawSummary)
                    )
                    return .completed(summary: rawSummary, stepsExecuted: stepsExecuted)
                }

                guard let action = step.action else {
                    break
                }

                if isCancelled || Task.isCancelled {
                    return .cancelled(stepsExecuted: stepsExecuted)
                }

                let resolvedTargetNode = resolveTargetNode(for: action, in: snapshot.axSnapshot)
                let ctx = await environment.safetyContext(resolvedTargetNode, step.thought)
                let decision = safetyPolicy.evaluate(action: action, context: ctx)

                _ = try? await environment.traceRecorder?.record(
                    kind: .safetyDecision,
                    summary: "Step \(stepIndex) safety -> \(decision)"
                )

                switch decision {
                case .block(let reason):
                    previousSteps.append("Step \(stepIndex) BLOCKED: \(reason)")
                    await environment.onProgress(
                        WorkerProgressUpdate(state: .running, stepIndex: stepIndex, message: "Blocked: \(reason)")
                    )
                    if ctx.emergencyStopped || ctx.humanTakeoverActive {
                        return .cancelled(stepsExecuted: stepsExecuted)
                    }

                case .downgradeToHighlight(let reason):
                    if let point = action.targetPoint ?? resolvedTargetNode?.frame?.center {
                        let rect = resolvedTargetNode?.frame
                            ?? NormalizedRect(x: max(0, point.x - 25), y: max(0, point.y - 18), width: 50, height: 36)
                        await environment.showAnnotation(
                            AnnotationItem(
                                rect: rect,
                                style: .highlight,
                                label: action.targetHint ?? "Preview",
                                colorHex: "#38BDF8",
                                ttlSeconds: 4.0
                            )
                        )
                    }
                    previousSteps.append("Step \(stepIndex) PREVIEW ONLY: \(reason)")
                    await environment.onProgress(
                        WorkerProgressUpdate(state: .running, stepIndex: stepIndex, message: reason)
                    )

                case .requireConfirmation(let reason, let category):
                    if let point = action.targetPoint ?? resolvedTargetNode?.frame?.center {
                        let rect = resolvedTargetNode?.frame
                            ?? NormalizedRect(x: max(0, point.x - 30), y: max(0, point.y - 20), width: 60, height: 40)
                        await environment.showAnnotation(
                            AnnotationItem(
                                rect: rect,
                                style: .highlight,
                                label: "Confirm: \(action.targetHint ?? category.rawValue)",
                                colorHex: "#F59E0B",
                                ttlSeconds: 15.0
                            )
                        )
                    }
                    await environment.onProgress(
                        WorkerProgressUpdate(
                            state: .awaitingConfirmation,
                            stepIndex: stepIndex,
                            message: "Awaiting confirmation: \(reason)"
                        )
                    )
                    let approved = await environment.requestConfirmation(action, reason, category)
                    if isCancelled || Task.isCancelled {
                        return .cancelled(stepsExecuted: stepsExecuted)
                    }
                    guard approved else {
                        previousSteps.append("Step \(stepIndex) DENIED by user: \(reason)")
                        await environment.onProgress(
                            WorkerProgressUpdate(state: .running, stepIndex: stepIndex, message: "User denied action")
                        )
                        continue
                    }
                    try await performActionWithCue(
                        action: action,
                        targetNode: resolvedTargetNode,
                        snapshot: snapshot,
                        environment: environment,
                        stepIndex: stepIndex
                    )
                    stepsExecuted += 1
                    previousSteps.append("Step \(stepIndex) CONFIRMED & EXECUTED: \(step.thought)")

                case .allow:
                    try await performActionWithCue(
                        action: action,
                        targetNode: resolvedTargetNode,
                        snapshot: snapshot,
                        environment: environment,
                        stepIndex: stepIndex
                    )
                    stepsExecuted += 1
                    previousSteps.append("Step \(stepIndex) EXECUTED: \(step.thought)")
                }
            } catch {
                _ = try? await environment.traceRecorder?.record(
                    kind: .error,
                    summary: "Worker step \(stepIndex) error: \(error.localizedDescription)"
                )
                await environment.onProgress(
                    WorkerProgressUpdate(
                        state: .failed,
                        stepIndex: stepIndex,
                        message: "Error: \(error.localizedDescription)"
                    )
                )
                return .failed(reason: error.localizedDescription, stepsExecuted: stepsExecuted)
            }
        }

        await environment.onProgress(
            WorkerProgressUpdate(
                state: .completed,
                stepIndex: maxSteps,
                message: "Reached max steps (\(maxSteps))"
            )
        )
        return .reachedMaxSteps(stepsExecuted: stepsExecuted)
    }

    private func resolveTargetNode(for action: ControlAction, in axSnapshot: AXWindowSnapshot?) -> AXElementNode? {
        if case .clickElement(let elementID, _, _) = action {
            return axSnapshot?.root?.findNode(byID: elementID)
        }
        return nil
    }

    private func performActionWithCue(
        action: ControlAction,
        targetNode: AXElementNode?,
        snapshot: WorkerSnapshotBundle,
        environment: WorkerEnvironment,
        stepIndex: Int
    ) async throws {
        if case .annotate(let item) = action {
            await environment.showAnnotation(item)
            return
        }
        if let point = action.targetPoint ?? targetNode?.frame?.center {
            await environment.showAnnotation(
                AnnotationItem(
                    rect: NormalizedRect(x: max(0, point.x - 12), y: max(0, point.y - 12), width: 24, height: 24),
                    style: .ripple,
                    label: nil,
                    colorHex: "#F59E0B",
                    ttlSeconds: 1.2
                )
            )
        }
        try await environment.executeAction(action, snapshot.displayGeometry, snapshot.axSnapshot)
        _ = try? await environment.traceRecorder?.record(
            kind: .actionExecuted,
            summary: "Step \(stepIndex): executed \(action)"
        )
        await environment.onProgress(
            WorkerProgressUpdate(state: .running, stepIndex: stepIndex, message: "Completed step \(stepIndex)")
        )
    }
}
