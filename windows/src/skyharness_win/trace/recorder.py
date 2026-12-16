from __future__ import annotations

import json
import os
import sys
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from ..core.models import WindowSnapshot


@dataclass(frozen=True)
class TraceEvent:
    id: str
    session_id: str
    timestamp: str
    kind: str
    summary: str
    latency_ms: int | None = None
    payload_json: str | None = None
    snapshot_file_name: str | None = None

    def to_wire_dict(self) -> dict[str, Any]:
        """Matches macOS `SkyTrace.TraceEvent` JSONL schema identically for cross-OS replay."""
        out: dict[str, Any] = {
            "id": self.id,
            "kind": self.kind,
            "sessionID": self.session_id,
            "summary": self.summary,
            "timestamp": self.timestamp,
        }
        if self.latency_ms is not None:
            out["latencyMs"] = self.latency_ms
        if self.payload_json is not None:
            out["payloadJSON"] = self.payload_json
        if self.snapshot_file_name is not None:
            out["snapshotFileName"] = self.snapshot_file_name
        return out

    @classmethod
    def from_wire_dict(cls, raw: dict[str, Any]) -> TraceEvent:
        return cls(
            id=str(raw["id"]),
            session_id=str(raw["sessionID"]),
            timestamp=str(raw["timestamp"]),
            kind=str(raw["kind"]),
            summary=str(raw["summary"]),
            latency_ms=int(raw["latencyMs"]) if raw.get("latencyMs") is not None else None,
            payload_json=str(raw["payloadJSON"]) if raw.get("payloadJSON") is not None else None,
            snapshot_file_name=str(raw["snapshotFileName"]) if raw.get("snapshotFileName") is not None else None,
        )


@dataclass(frozen=True)
class TraceSessionSummary:
    session_id: str
    directory: Path
    event_count: int
    started_at: str | None
    last_event_at: str | None


class TraceRecorder:
    """Persists JSONL session traces and local JPEG / UIA snapshots compatible with macOS SkyTrace."""

    def __init__(self, base_directory: Path, session_id: str | None = None) -> None:
        self.session_id = session_id or self.make_session_id()
        self.session_directory = base_directory / self.session_id
        self.session_directory.mkdir(parents=True, exist_ok=True)
        self._events_file = self.session_directory / "events.jsonl"
        self._events_file.touch(exist_ok=True)
        self._snapshot_counter = 0

    @staticmethod
    def make_session_id() -> str:
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H-%M-%SZ")
        return f"session-{stamp}-{uuid.uuid4().hex[:6]}"

    @staticmethod
    def default_base_directory() -> Path:
        if sys.platform == "win32":
            local_app = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
            return Path(local_app) / "SkyHarness" / "Traces"
        return Path.home() / "Library" / "Application Support" / "SkyHarness" / "Traces"

    def record(
        self,
        kind: str,
        summary: str,
        latency_ms: int | None = None,
        payload_json: str | None = None,
        snapshot_file_name: str | None = None,
    ) -> TraceEvent:
        event = TraceEvent(
            id=str(uuid.uuid4()),
            session_id=self.session_id,
            timestamp=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            kind=kind,
            summary=summary,
            latency_ms=latency_ms,
            payload_json=payload_json,
            snapshot_file_name=snapshot_file_name,
        )
        line = json.dumps(event.to_wire_dict(), sort_keys=True, ensure_ascii=False)
        with self._events_file.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
        return event

    def save_frame_snapshot(self, jpeg_data: bytes) -> str:
        self._snapshot_counter += 1
        name = f"frame-{self._snapshot_counter:04d}.jpg"
        (self.session_directory / name).write_bytes(jpeg_data)
        return name

    def save_uia_snapshot(self, snapshot: WindowSnapshot) -> str:
        self._snapshot_counter += 1
        name = f"ax-{self._snapshot_counter:04d}.json"
        (self.session_directory / name).write_text(
            json.dumps(snapshot.to_dict(), indent=2, sort_keys=True, ensure_ascii=False),
            encoding="utf-8",
        )
        return name


class TraceLoader:
    @staticmethod
    def load_events(session_directory: Path) -> list[TraceEvent]:
        events_file = session_directory / "events.jsonl"
        events: list[TraceEvent] = []
        for line in events_file.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if not stripped:
                continue
            events.append(TraceEvent.from_wire_dict(json.loads(stripped)))
        return events

    @staticmethod
    def list_sessions(base_directory: Path) -> list[TraceSessionSummary]:
        if not base_directory.exists():
            return []
        sessions: list[TraceSessionSummary] = []
        for entry in base_directory.iterdir():
            if not entry.is_dir():
                continue
            events_file = entry / "events.jsonl"
            if not events_file.exists():
                continue
            try:
                events = TraceLoader.load_events(entry)
            except Exception:
                continue
            sessions.append(
                TraceSessionSummary(
                    session_id=entry.name,
                    directory=entry,
                    event_count=len(events),
                    started_at=events[0].timestamp if events else None,
                    last_event_at=events[-1].timestamp if events else None,
                )
            )
        sessions.sort(key=lambda s: s.started_at or "", reverse=True)
        return sessions
