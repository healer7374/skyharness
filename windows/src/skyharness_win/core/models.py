from __future__ import annotations

import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import Enum
from typing import Any

from .geometry import DisplayGeometry, NormalizedPoint, NormalizedRect


class OperatingMode(str, Enum):
    GUIDE = "guide"
    ACT = "act"


class VoiceTriggerMode(str, Enum):
    TOGGLE_SESSION = "toggleSession"
    PUSH_TO_TALK = "pushToTalk"


class AudioMonitoringMode(str, Enum):
    SPEAKER = "speaker"
    HEADSET = "headset"


class MouseButton(str, Enum):
    LEFT = "left"
    RIGHT = "right"
    MIDDLE = "middle"


class KeyModifier(str, Enum):
    CONTROL = "control"
    ALT = "alt"
    SHIFT = "shift"
    WIN = "win"
    # Accept macOS aliases cleanly so prompts/traces remain interoperable
    COMMAND = "command"
    OPTION = "option"


class VoiceVisualPhase(str, Enum):
    STANDBY = "standby"
    LISTENING = "listening"
    THINKING = "thinking"
    EXECUTING = "executing"


class LiveSessionState(str, Enum):
    IDLE = "idle"
    CONNECTING = "connecting"
    RECONNECTING = "reconnecting"
    LISTENING = "listening"
    SPEAKING = "speaking"
    EXECUTING_FAST_ACTION = "executingFastAction"
    RUNNING_WORKER_TASK = "runningWorkerTask"
    AWAITING_CONFIRMATION = "awaitingConfirmation"
    PAUSED_BY_TAKEOVER = "pausedByTakeover"
    EMERGENCY_STOPPED = "emergencyStopped"

    @property
    def visual_phase(self) -> VoiceVisualPhase:
        if self in (LiveSessionState.IDLE, LiveSessionState.PAUSED_BY_TAKEOVER, LiveSessionState.EMERGENCY_STOPPED):
            return VoiceVisualPhase.STANDBY
        if self == LiveSessionState.LISTENING:
            return VoiceVisualPhase.LISTENING
        if self in (LiveSessionState.CONNECTING, LiveSessionState.RECONNECTING, LiveSessionState.SPEAKING):
            return VoiceVisualPhase.THINKING
        return VoiceVisualPhase.EXECUTING


class TaskRunState(str, Enum):
    QUEUED = "queued"
    RUNNING = "running"
    AWAITING_CONFIRMATION = "awaitingConfirmation"
    COMPLETED = "completed"
    CANCELLED = "cancelled"
    FAILED = "failed"


class AnnotationStyle(str, Enum):
    HIGHLIGHT = "highlight"
    ARROW = "arrow"
    LABEL = "label"
    RIPPLE = "ripple"


@dataclass
class AnnotationItem:
    rect: NormalizedRect
    style: AnnotationStyle = AnnotationStyle.HIGHLIGHT
    label: str | None = None
    badge_number: int | None = None
    color_hex: str = "#38BDF8"
    ttl_seconds: float | None = 4.0
    from_point: NormalizedPoint | None = None
    id: str = field(default_factory=lambda: str(uuid.uuid4()))


@dataclass
class UIElementNode:
    """Codable snapshot of a Windows UI Automation (UIA) control node."""

    id: str
    control_type: str
    automation_id: str | None = None
    name: str | None = None
    value_preview: str | None = None
    frame: NormalizedRect | None = None
    is_enabled: bool = True
    is_focused: bool = False
    is_password: bool = False
    patterns: list[str] = field(default_factory=list)
    children: list[UIElementNode] = field(default_factory=list)

    @property
    def searchable_label(self) -> str:
        parts = [self.name, self.automation_id, self.value_preview, self.control_type]
        return " ".join(p for p in parts if p)

    def find_node(self, target_id: str) -> UIElementNode | None:
        if self.id == target_id:
            return self
        for child in self.children:
            found = child.find_node(target_id)
            if found is not None:
                return found
        return None

    def flattened(self) -> list[UIElementNode]:
        out: list[UIElementNode] = [self]
        for child in self.children:
            out.extend(child.flattened())
        return out

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "role": self.control_type,
            "automationID": self.automation_id,
            "title": self.name,
            "valuePreview": None if self.is_password else self.value_preview,
            "frame": self.frame.to_dict() if self.frame else None,
            "isEnabled": self.is_enabled,
            "isFocused": self.is_focused,
            "isSecureTextField": self.is_password,
            "actions": self.patterns,
            "children": [c.to_dict() for c in self.children],
        }


@dataclass
class WindowSnapshot:
    app_name: str
    process_name: str | None
    process_id: int
    window_title: str | None
    root: UIElementNode | None
    total_node_count: int
    captured_at: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())

    def to_dict(self) -> dict[str, Any]:
        return {
            "appName": self.app_name,
            "bundleIdentifier": self.process_name,
            "processID": self.process_id,
            "windowTitle": self.window_title,
            "capturedAt": self.captured_at,
            "root": self.root.to_dict() if self.root else None,
            "totalNodeCount": self.total_node_count,
        }


@dataclass
class ScreenFrameMetadata:
    display_geometry: DisplayGeometry
    excluded_processes: list[str]
    masked_window_count: int
    byte_count: int
    captured_at: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())


@dataclass
class CapturedFrame:
    jpeg_bytes: bytes
    metadata: ScreenFrameMetadata


@dataclass(frozen=True)
class ControlAction:
    """Unified atomic action emitted by Fast Path or Background Worker."""

    kind: str  # click, clickElement, typeText, keyCombo, scroll, openApp, annotate, clearAnnotations, wait
    point: NormalizedPoint | None = None
    button: MouseButton = MouseButton.LEFT
    click_count: int = 1
    element_id: str | None = None
    text: str | None = None
    use_clipboard: bool = True
    key: str | None = None
    modifiers: tuple[KeyModifier, ...] = ()
    delta_x: int = 0
    delta_y: int = 0
    app_name: str | None = None
    annotation: AnnotationItem | None = None
    wait_ms: int = 0
    target_hint: str | None = None

    @property
    def is_mutating_input(self) -> bool:
        return self.kind not in {"annotate", "clearAnnotations", "wait"}

    @property
    def target_point(self) -> NormalizedPoint | None:
        if self.point is not None:
            return self.point
        if self.annotation is not None:
            return self.annotation.rect.center
        return None


@dataclass(frozen=True)
class RealtimeToolCall:
    id: str
    name: str
    arguments_json: str


@dataclass(frozen=True)
class RealtimeToolResponse:
    call_id: str
    name: str
    output_json: str
    is_error: bool = False


@dataclass(frozen=True)
class RealtimeSessionEvent:
    kind: str  # connected, reconnecting, sessionResumptionHandleUpdated, serverGoAway, audioOutputPCM, inputTranscript, outputTranscript, toolCallRequested, interrupted, disconnected, error
    audio_pcm: bytes | None = None
    text: str | None = None
    is_final: bool = False
    tool_call: RealtimeToolCall | None = None
    reason: str | None = None
    attempt: int | None = None
    delay_seconds: float | None = None


@dataclass
class WorkerObservation:
    goal: str
    step_index: int
    screenshot_jpeg: bytes | None
    display_geometry: DisplayGeometry
    uia_snapshot: WindowSnapshot | None
    previous_steps: list[str] = field(default_factory=list)
    steering_notes: list[str] = field(default_factory=list)
    desktop_context: str | None = None


@dataclass
class WorkerStepResult:
    thought: str
    action: ControlAction | None = None
    is_completed: bool = False
    summary: str | None = None
    latency_ms: int = 0
