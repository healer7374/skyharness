from __future__ import annotations

import json
from dataclasses import dataclass

from ..core.geometry import NormalizedPoint, NormalizedRect
from ..core.models import (
    AnnotationItem,
    AnnotationStyle,
    ControlAction,
    KeyModifier,
    MouseButton,
    RealtimeToolCall,
)


@dataclass(frozen=True)
class DispatchedLiveCommand:
    kind: str  # controlAction, dispatchTask, steerTask, cancelTask, confirmPendingAction
    action: ControlAction | None = None
    text: str | None = None
    approved: bool | None = None


class FastPathToolDispatcher:
    """Translates Gemini Live tool calls into typed Fast/Slow commands (1:1 parity with macOS)."""

    @staticmethod
    def parse(tool_call: RealtimeToolCall) -> DispatchedLiveCommand:
        try:
            args = json.loads(tool_call.arguments_json) if tool_call.arguments_json else {}
        except Exception as exc:
            raise ValueError(f"Malformed tool JSON for '{tool_call.name}': {exc}") from exc
        if not isinstance(args, dict):
            args = {}

        name = tool_call.name
        if name == "highlight_region":
            x, y, w, h = args.get("x"), args.get("y"), args.get("width"), args.get("height")
            if None in (x, y, w, h):
                raise ValueError("highlight_region requires x, y, width, height.")
            item = AnnotationItem(
                rect=NormalizedRect(float(x), float(y), float(w), float(h)),
                style=AnnotationStyle.HIGHLIGHT,
                label=args.get("label"),
                color_hex="#38BDF8",
                ttl_seconds=5.0,
            )
            return DispatchedLiveCommand(kind="controlAction", action=ControlAction(kind="annotate", annotation=item))

        if name == "draw_arrow":
            fx, fy, tx, ty = args.get("from_x"), args.get("from_y"), args.get("to_x"), args.get("to_y")
            if None in (fx, fy, tx, ty):
                raise ValueError("draw_arrow requires from_x, from_y, to_x, to_y.")
            item = AnnotationItem(
                rect=NormalizedRect(max(0.0, float(tx) - 20.0), max(0.0, float(ty) - 20.0), 40.0, 40.0),
                style=AnnotationStyle.ARROW,
                label=args.get("label"),
                color_hex="#34D399",
                ttl_seconds=5.0,
                from_point=NormalizedPoint(float(fx), float(fy)),
            )
            return DispatchedLiveCommand(kind="controlAction", action=ControlAction(kind="annotate", annotation=item))

        if name == "clear_annotations":
            return DispatchedLiveCommand(kind="controlAction", action=ControlAction(kind="clearAnnotations"))

        if name == "click_point":
            if args.get("x") is None or args.get("y") is None:
                raise ValueError("click_point requires x and y.")
            btn_raw = str(args.get("button", "left")).lower()
            button = MouseButton(btn_raw) if btn_raw in ("left", "right", "middle") else MouseButton.LEFT
            return DispatchedLiveCommand(
                kind="controlAction",
                action=ControlAction(
                    kind="click",
                    point=NormalizedPoint(float(args["x"]), float(args["y"])),
                    button=button,
                    click_count=max(1, int(args.get("click_count", 1))),
                    target_hint=args.get("target_hint"),
                ),
            )

        if name == "click_element":
            eid = args.get("element_id")
            if not eid:
                raise ValueError("click_element requires element_id.")
            fallback = (
                NormalizedPoint(float(args["x"]), float(args["y"]))
                if args.get("x") is not None and args.get("y") is not None
                else None
            )
            return DispatchedLiveCommand(
                kind="controlAction",
                action=ControlAction(
                    kind="clickElement",
                    element_id=str(eid),
                    point=fallback,
                    target_hint=args.get("target_hint"),
                ),
            )

        if name == "type_text":
            if args.get("text") is None:
                raise ValueError("type_text requires text.")
            return DispatchedLiveCommand(
                kind="controlAction",
                action=ControlAction(
                    kind="typeText",
                    text=str(args["text"]),
                    use_clipboard=True,
                    target_hint=args.get("target_hint"),
                ),
            )

        if name == "key_combo":
            key = args.get("key")
            if not key:
                raise ValueError("key_combo requires key.")
            mods: list[KeyModifier] = []
            for m in args.get("modifiers") or []:
                try:
                    mods.append(KeyModifier(str(m).lower()))
                except ValueError:
                    pass
            return DispatchedLiveCommand(
                kind="controlAction",
                action=ControlAction(
                    kind="keyCombo",
                    key=str(key),
                    modifiers=tuple(mods),
                    target_hint=args.get("target_hint"),
                ),
            )

        if name == "scroll":
            if args.get("delta_y") is None:
                raise ValueError("scroll requires delta_y.")
            pt = (
                NormalizedPoint(float(args["x"]), float(args["y"]))
                if args.get("x") is not None and args.get("y") is not None
                else None
            )
            return DispatchedLiveCommand(
                kind="controlAction",
                action=ControlAction(
                    kind="scroll",
                    point=pt,
                    delta_x=int(args.get("delta_x", 0)),
                    delta_y=int(args["delta_y"]),
                ),
            )

        if name == "open_app":
            app = args.get("name")
            if not app:
                raise ValueError("open_app requires name.")
            return DispatchedLiveCommand(kind="controlAction", action=ControlAction(kind="openApp", app_name=str(app)))

        if name == "dispatch_task":
            goal = args.get("goal")
            if not goal:
                raise ValueError("dispatch_task requires goal.")
            return DispatchedLiveCommand(kind="dispatchTask", text=str(goal))

        if name == "steer_task":
            inst = args.get("instruction")
            if not inst:
                raise ValueError("steer_task requires instruction.")
            return DispatchedLiveCommand(kind="steerTask", text=str(inst))

        if name == "cancel_task":
            return DispatchedLiveCommand(kind="cancelTask")

        if name == "confirm_pending_action":
            approved = args.get("approved")
            if not isinstance(approved, bool):
                raise ValueError("confirm_pending_action requires boolean approved.")
            return DispatchedLiveCommand(kind="confirmPendingAction", approved=approved)

        raise ValueError(f"Unknown live tool '{name}'.")
