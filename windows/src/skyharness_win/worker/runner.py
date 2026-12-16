from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from dataclasses import dataclass

from ..core.geometry import DisplayGeometry, NormalizedRect
from ..core.models import (
    AnnotationItem,
    AnnotationStyle,
    ControlAction,
    TaskRunState,
    UIElementNode,
    WindowSnapshot,
    WorkerObservation,
)
from ..core.safety import HighRiskCategory, SafetyEvaluationContext, SafetyPolicyEngine
from ..trace.recorder import TraceRecorder
from .providers import WorkerModelProvider


@dataclass(frozen=True)
class WorkerProgressUpdate:
    state: TaskRunState
    step_index: int
    message: str


@dataclass
class WorkerSnapshotBundle:
    screenshot_jpeg: bytes | None
    uia_snapshot: WindowSnapshot | None
    display_geometry: DisplayGeometry


@dataclass(frozen=True)
class WorkerTaskOutcome:
    kind: str  # completed, cancelled, reachedMaxSteps, failed
    steps_executed: int
    summary: str | None = None
    reason: str | None = None


@dataclass
class WorkerEnvironment:
    observe: Callable[[], Awaitable[WorkerSnapshotBundle]]
    safety_context: Callable[[UIElementNode | None, str], Awaitable[SafetyEvaluationContext]]
    request_confirmation: Callable[[ControlAction, str, HighRiskCategory], Awaitable[bool]]
    show_annotation: Callable[[AnnotationItem], Awaitable[None]]
    execute_action: Callable[[ControlAction, DisplayGeometry, WindowSnapshot | None], Awaitable[None]]
    on_progress: Callable[[WorkerProgressUpdate], Awaitable[None]]
    trace_recorder: TraceRecorder | None = None


class WorkerTaskRunner:
    """Async multi-step `Observe -> Safety -> Act -> Verify` Worker matching macOS `SkyWorker`."""

    def __init__(self, safety_policy: SafetyPolicyEngine | None = None) -> None:
        self._safety = safety_policy or SafetyPolicyEngine()
        self._steering_queue: list[str] = []
        self._cancelled = False
        self._lock = asyncio.Lock()

    async def steer(self, instruction: str) -> None:
        async with self._lock:
            self._steering_queue.append(instruction)

    async def cancel(self) -> None:
        async with self._lock:
            self._cancelled = True

    async def reset(self) -> None:
        async with self._lock:
            self._steering_queue.clear()
            self._cancelled = False

    async def _drain_steering(self) -> list[str]:
        async with self._lock:
            notes = list(self._steering_queue)
            self._steering_queue.clear()
            return notes

    async def _is_cancelled(self) -> bool:
        async with self._lock:
            return self._cancelled

    async def run_task(
        self,
        goal: str,
        provider: WorkerModelProvider,
        environment: WorkerEnvironment,
        max_steps: int = 10,
    ) -> WorkerTaskOutcome:
        await self.reset()
        previous_steps: list[str] = []
        steps_executed = 0

        await environment.on_progress(
            WorkerProgressUpdate(TaskRunState.RUNNING, 0, f"Started task: {goal}")
        )

        for step_idx in range(1, max(1, max_steps) + 1):
            if await self._is_cancelled():
                await environment.on_progress(
                    WorkerProgressUpdate(TaskRunState.CANCELLED, step_idx, "Task cancelled")
                )
                return WorkerTaskOutcome(kind="cancelled", steps_executed=steps_executed)

            try:
                snap = await environment.observe()
                steering = await self._drain_steering()
                obs = WorkerObservation(
                    goal=goal,
                    step_index=step_idx,
                    screenshot_jpeg=snap.screenshot_jpeg,
                    display_geometry=snap.display_geometry,
                    uia_snapshot=snap.uia_snapshot,
                    previous_steps=list(previous_steps),
                    steering_notes=steering,
                )
                step = await provider.plan_next_step(obs)
                if environment.trace_recorder:
                    environment.trace_recorder.record(
                        kind="workerStep",
                        summary=f"Step {step_idx}: {step.thought}",
                        latency_ms=step.latency_ms,
                    )

                if step.is_completed:
                    summary = step.summary or step.thought or "Task completed."
                    await environment.on_progress(
                        WorkerProgressUpdate(TaskRunState.COMPLETED, step_idx, summary)
                    )
                    return WorkerTaskOutcome(kind="completed", steps_executed=steps_executed, summary=summary)

                action = step.action
                if action is None:
                    previous_steps.append(f"Step {step_idx}: No action emitted ({step.thought})")
                    continue

                if await self._is_cancelled():
                    return WorkerTaskOutcome(kind="cancelled", steps_executed=steps_executed)

                target_node = (
                    snap.uia_snapshot.root.find_node(action.element_id)
                    if (action.kind == "clickElement" and action.element_id and snap.uia_snapshot and snap.uia_snapshot.root)
                    else None
                )
                ctx = await environment.safety_context(target_node, step.thought)
                decision = self._safety.evaluate(action, ctx)

                if environment.trace_recorder:
                    environment.trace_recorder.record(
                        kind="safetyDecision",
                        summary=f"Step {step_idx} safety -> {decision.verdict}",
                    )

                if decision.verdict == "block":
                    previous_steps.append(f"Step {step_idx} BLOCKED: {decision.reason}")
                    if ctx.emergency_stopped or ctx.human_takeover_active:
                        return WorkerTaskOutcome(kind="cancelled", steps_executed=steps_executed)
                    continue

                if decision.verdict == "downgradeToHighlight":
                    pt = action.target_point or (target_node.frame.center if target_node and target_node.frame else None)
                    if pt is not None:
                        rect = (
                            target_node.frame
                            if target_node and target_node.frame
                            else NormalizedRect(max(0.0, pt.x - 25.0), max(0.0, pt.y - 18.0), 50.0, 36.0)
                        )
                        await environment.show_annotation(
                            AnnotationItem(
                                rect=rect,
                                style=AnnotationStyle.HIGHLIGHT,
                                label=action.target_hint or "Preview",
                                color_hex="#38BDF8",
                                ttl_seconds=4.0,
                            )
                        )
                    previous_steps.append(f"Step {step_idx} PREVIEW ONLY: {decision.reason}")
                    continue

                if decision.verdict == "requireConfirmation":
                    pt = action.target_point or (target_node.frame.center if target_node and target_node.frame else None)
                    cat = decision.category or HighRiskCategory.MESSAGING
                    if pt is not None:
                        rect = (
                            target_node.frame
                            if target_node and target_node.frame
                            else NormalizedRect(max(0.0, pt.x - 30.0), max(0.0, pt.y - 20.0), 60.0, 40.0)
                        )
                        await environment.show_annotation(
                            AnnotationItem(
                                rect=rect,
                                style=AnnotationStyle.HIGHLIGHT,
                                label=f"Confirm: {action.target_hint or cat.value}",
                                color_hex="#F59E0B",
                                ttl_seconds=15.0,
                            )
                        )
                    await environment.on_progress(
                        WorkerProgressUpdate(
                            TaskRunState.AWAITING_CONFIRMATION,
                            step_idx,
                            f"Awaiting confirmation: {decision.reason}",
                        )
                    )
                    approved = await environment.request_confirmation(action, decision.reason or "", cat)
                    if await self._is_cancelled():
                        return WorkerTaskOutcome(kind="cancelled", steps_executed=steps_executed)
                    if not approved:
                        previous_steps.append(f"Step {step_idx} DENIED by user: {decision.reason}")
                        continue

                await self._execute_with_cue(action, target_node, snap, environment, step_idx)
                steps_executed += 1
                previous_steps.append(f"Step {step_idx} EXECUTED: {step.thought}")

            except Exception as exc:
                if environment.trace_recorder:
                    environment.trace_recorder.record(kind="error", summary=f"Step {step_idx} error: {exc}")
                await environment.on_progress(
                    WorkerProgressUpdate(TaskRunState.FAILED, step_idx, f"Error: {exc}")
                )
                return WorkerTaskOutcome(kind="failed", steps_executed=steps_executed, reason=str(exc))

        return WorkerTaskOutcome(kind="reachedMaxSteps", steps_executed=steps_executed)

    @staticmethod
    async def _execute_with_cue(
        action: ControlAction,
        target_node: UIElementNode | None,
        snap: WorkerSnapshotBundle,
        environment: WorkerEnvironment,
        step_idx: int,
    ) -> None:
        if action.kind == "annotate" and action.annotation is not None:
            await environment.show_annotation(action.annotation)
            return
        pt = action.target_point or (target_node.frame.center if target_node and target_node.frame else None)
        if pt is not None:
            await environment.show_annotation(
                AnnotationItem(
                    rect=NormalizedRect(max(0.0, pt.x - 12.0), max(0.0, pt.y - 12.0), 24.0, 24.0),
                    style=AnnotationStyle.RIPPLE,
                    color_hex="#F59E0B",
                    ttl_seconds=1.2,
                )
            )
        await environment.execute_action(action, snap.display_geometry, snap.uia_snapshot)
        if environment.trace_recorder:
            environment.trace_recorder.record(kind="actionExecuted", summary=f"Step {step_idx}: executed {action.kind}")
        await environment.on_progress(
            WorkerProgressUpdate(TaskRunState.RUNNING, step_idx, f"Completed step {step_idx}")
        )
