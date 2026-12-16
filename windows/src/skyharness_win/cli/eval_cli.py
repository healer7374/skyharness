from __future__ import annotations

import argparse
import asyncio
import json
import sys
from pathlib import Path

from ..core.config import KeyringCredentialStore, ProviderEndpointConfig, ProviderKind
from ..core.geometry import DisplayGeometry, NormalizedPoint, ScreenRect
from ..core.models import ControlAction, OperatingMode, UIElementNode, WindowSnapshot, WorkerObservation, WorkerStepResult
from ..core.safety import SafetyEvaluationContext, SafetyPolicyEngine
from ..trace.recorder import TraceLoader, TraceRecorder
from ..worker.providers import WorkerModelProvider, WorkerProviderFactory


class _OfflineMockProvider:
    def __init__(self, model: str) -> None:
        self.endpoint = ProviderEndpointConfig(kind=ProviderKind.GEMINI, model=model)

    async def plan_next_step(self, observation: WorkerObservation) -> WorkerStepResult:
        return WorkerStepResult(
            thought=f"Mock Windows eval step {observation.step_index} for '{observation.goal}'",
            action=ControlAction(kind="click", point=NormalizedPoint(500, 500), target_hint="Mock Target"),
            is_completed=False,
            summary=None,
            latency_ms=1,
        )


def _default_model(provider: str) -> str:
    return {
        "gemini": "gemini-3.5-flash-lite",
        "doubao": "doubao-1-5-vision-pro-32k-250115",
        "ark": "doubao-1-5-vision-pro-32k-250115",
        "volcengine": "doubao-1-5-vision-pro-32k-250115",
        "anthropic": "claude-sonnet-4-20250514",
        "claude": "claude-sonnet-4-20250514",
        "openai": "gpt-4.1",
        "openai-compatible": "gpt-4.1",
    }.get(provider.lower(), "offline-mock-v1")


def _make_provider(name: str, model: str, base_url: str | None) -> WorkerModelProvider:
    lower = name.lower()
    if lower == "gemini":
        return WorkerProviderFactory.make_provider(ProviderEndpointConfig(ProviderKind.GEMINI, model, base_url))
    if lower in ("doubao", "ark", "volcengine"):
        return WorkerProviderFactory.make_provider(ProviderEndpointConfig(ProviderKind.DOUBAO, model, base_url))
    if lower in ("anthropic", "claude"):
        return WorkerProviderFactory.make_provider(ProviderEndpointConfig(ProviderKind.ANTHROPIC, model, base_url))
    if lower in ("openai", "openai-compatible"):
        return WorkerProviderFactory.make_provider(
            ProviderEndpointConfig(ProviderKind.OPENAI_COMPATIBLE, model, base_url)
        )
    return _OfflineMockProvider(model)


def _decode_window_snapshot(path: Path) -> WindowSnapshot | None:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        return WindowSnapshot(
            app_name=str(raw.get("appName", "Unknown")),
            process_name=raw.get("bundleIdentifier"),
            process_id=int(raw.get("processID", 0)),
            window_title=raw.get("windowTitle"),
            root=_decode_node(raw.get("root")) if isinstance(raw.get("root"), dict) else None,
            total_node_count=int(raw.get("totalNodeCount", 0)),
        )
    except Exception:
        return None


def _decode_node(raw: dict) -> UIElementNode:
    return UIElementNode(
        id=str(raw.get("id", "uia-0")),
        control_type=str(raw.get("role", "Unknown")),
        automation_id=raw.get("automationID"),
        name=raw.get("title"),
        value_preview=raw.get("valuePreview"),
        is_enabled=bool(raw.get("isEnabled", True)),
        is_focused=bool(raw.get("isFocused", False)),
        is_password=bool(raw.get("isSecureTextField", False)),
        children=[_decode_node(c) for c in (raw.get("children") or []) if isinstance(c, dict)],
    )


async def _run_bench(args: argparse.Namespace) -> int:
    session_dir = Path(args.session_dir)
    events = TraceLoader.load_events(session_dir)
    frame_events = [e for e in events if e.kind == "screenCaptured" and e.snapshot_file_name]
    ax_events = [e for e in events if e.kind == "axCaptured" and e.snapshot_file_name]
    sample_count = max(len(frame_events), len(ax_events), 1)

    model = args.model or _default_model(args.provider)
    provider = _make_provider(args.provider, model, args.base_url)
    safety = SafetyPolicyEngine()

    print(
        f"Benchmarking session '{session_dir.name}' with provider={args.provider} "
        f"model={model} samples={sample_count}"
    )
    latencies: list[int] = []
    valid = 0
    for idx in range(sample_count):
        jpeg = (
            (session_dir / frame_events[idx].snapshot_file_name).read_bytes()
            if idx < len(frame_events) and frame_events[idx].snapshot_file_name
            else None
        )
        uia = (
            _decode_window_snapshot(session_dir / ax_events[idx].snapshot_file_name)
            if idx < len(ax_events) and ax_events[idx].snapshot_file_name
            else None
        )
        obs = WorkerObservation(
            goal=args.goal,
            step_index=idx + 1,
            screenshot_jpeg=jpeg,
            display_geometry=DisplayGeometry(1, ScreenRect(0, 0, 1920, 1080), 1.0),
            uia_snapshot=uia,
        )
        try:
            res = await provider.plan_next_step(obs)
            valid += 1
            latencies.append(res.latency_ms)
            verdict = (
                safety.evaluate(res.action, SafetyEvaluationContext(mode=OperatingMode.ACT)).verdict
                if res.action
                else "no-action"
            )
            print(
                f'  Sample {idx + 1}: latency={res.latency_ms}ms | completed={res.is_completed} '
                f'| safety={verdict} | thought="{res.thought[:70]}"'
            )
        except Exception as exc:
            print(f"  Sample {idx + 1}: ERROR {exc}")

    avg = (sum(latencies) // len(latencies)) if latencies else 0
    print(f"Summary: valid={valid}/{sample_count} | avgLatency={avg}ms")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="skyharness-eval-win",
        description="SkyHarness Windows offline trace inspection & model benchmark harness",
    )
    sub = parser.add_subparsers(dest="command")

    p_list = sub.add_parser("list", help="List recorded session traces")
    p_list.add_argument("--dir", dest="base_dir", default=None)

    p_inspect = sub.add_parser("inspect", help="Print timeline and latencies of a trace session")
    p_inspect.add_argument("session_dir")

    p_bench = sub.add_parser("bench", help="Replay trace snapshots against Gemini / Claude / OpenAI-Compat / Mock")
    p_bench.add_argument("session_dir")
    p_bench.add_argument("--provider", default="mock")
    p_bench.add_argument("--model", default=None)
    p_bench.add_argument("--base-url", default=None)
    p_bench.add_argument("--goal", default="Inspect current screen and propose the next helpful desktop step.")

    sub.add_parser("check-config", help="Verify Gemini / Anthropic / OpenAI-Compatible credentials")

    ns = parser.parse_args(argv)
    if ns.command == "list":
        base = Path(ns.base_dir) if ns.base_dir else TraceRecorder.default_base_directory()
        sessions = TraceLoader.list_sessions(base)
        if not sessions:
            print(f"No trace sessions found in {base}")
            return 0
        print(f"Found {len(sessions)} trace session(s) in {base}:")
        for s in sessions:
            print(f"  - {s.session_id} | events={s.event_count} | started={s.started_at}")
        return 0

    if ns.command == "inspect":
        sdir = Path(ns.session_dir)
        events = TraceLoader.load_events(sdir)
        print(f"Session: {sdir.name} ({len(events)} events)")
        for i, ev in enumerate(events, start=1):
            lat = f" [{ev.latency_ms}ms]" if ev.latency_ms is not None else ""
            snap = f" (snapshot: {ev.snapshot_file_name})" if ev.snapshot_file_name else ""
            print(f"  {i}. [{ev.kind}]{lat} {ev.summary}{snap}")
        return 0

    if ns.command == "bench":
        return asyncio.run(_run_bench(ns))

    if ns.command == "check-config":
        store = KeyringCredentialStore()
        print("SkyHarness Windows Provider Credentials Status:")
        for p in ProviderKind:
            status = "configured" if store.api_key(p) else "missing"
            print(f"  - {p.display_name} ({p.env_var}): {status}")
        return 0

    parser.print_help()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
