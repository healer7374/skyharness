from __future__ import annotations

import ctypes
import sys
from pathlib import Path
from typing import Any

from ..core.geometry import CoordinateMapper, DisplayGeometry, ScreenRect
from ..core.models import UIElementNode, WindowSnapshot


def get_foreground_process_info() -> tuple[int, str | None]:
    """Returns `(pid, executable_name)` of the current foreground Windows application."""
    if sys.platform != "win32":
        return (0, None)
    try:
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32
        hwnd = user32.GetForegroundWindow()
        if not hwnd:
            return (0, None)
        pid = ctypes.c_ulong(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value == 0:
            return (0, None)
        handle = kernel32.OpenProcess(0x1000, False, pid.value)
        if not handle:
            return (int(pid.value), None)
        try:
            buf = ctypes.create_unicode_buffer(512)
            size = ctypes.c_ulong(512)
            if kernel32.QueryFullProcessImageNameW(handle, 0, buf, ctypes.byref(size)):
                return (int(pid.value), Path(buf.value).name)
        finally:
            kernel32.CloseHandle(handle)
        return (int(pid.value), None)
    except Exception:
        return (0, None)


class UIAutomationInspector:
    """Inspects Windows UI Automation (UIA) element trees from the foreground window
    while strictly redacting password fields (`IsPassword == True`)."""

    def capture_frontmost_window(
        self,
        display_geometry: DisplayGeometry,
        max_depth: int = 7,
        max_nodes: int = 220,
    ) -> WindowSnapshot | None:
        if sys.platform != "win32":
            return None
        try:
            import uiautomation as auto  # type: ignore[import-not-found]
        except Exception:
            return None

        try:
            with auto.UIAutomationInitializerInThread():
                window = auto.GetForegroundControl()
                if window is None:
                    return None
                pid, exe_name = get_foreground_process_info()
                counter = [0]
                root = self._extract_node(
                    control=window,
                    display_geometry=display_geometry,
                    depth=0,
                    max_depth=max_depth,
                    max_nodes=max_nodes,
                    counter=counter,
                )
                title = (getattr(window, "Name", "") or "").strip() or None
                app_name = Path(exe_name).stem if exe_name else (title or "Unknown")
                return WindowSnapshot(
                    app_name=app_name,
                    process_name=exe_name,
                    process_id=pid,
                    window_title=title,
                    root=root,
                    total_node_count=counter[0],
                )
        except Exception:
            return None

    def focused_element(self, display_geometry: DisplayGeometry) -> UIElementNode | None:
        if sys.platform != "win32":
            return None
        try:
            import uiautomation as auto  # type: ignore[import-not-found]
        except Exception:
            return None

        try:
            with auto.UIAutomationInitializerInThread():
                focused = auto.GetFocusedControl()
                if focused is None:
                    return None
                counter = [0]
                return self._extract_node(
                    control=focused,
                    display_geometry=display_geometry,
                    depth=0,
                    max_depth=0,
                    max_nodes=1,
                    counter=counter,
                )
        except Exception:
            return None

    def _extract_node(
        self,
        control: Any,
        display_geometry: DisplayGeometry,
        depth: int,
        max_depth: int,
        max_nodes: int,
        counter: list[int],
    ) -> UIElementNode:
        node_id = f"uia-{counter[0]}"
        counter[0] += 1

        control_type = str(getattr(control, "ControlTypeName", "UnknownControl"))
        automation_id = self._clean(getattr(control, "AutomationId", None))
        name = self._clean(getattr(control, "Name", None))
        is_enabled = bool(getattr(control, "IsEnabled", True))
        is_focused = bool(getattr(control, "HasKeyboardFocus", False))
        is_password = bool(getattr(control, "IsPassword", False))

        # Security invariant: NEVER read values of password controls.
        value_preview: str | None = None
        if not is_password:
            try:
                vp = control.GetValuePattern()
                if vp is not None:
                    value_preview = self._clean(getattr(vp, "Value", None))
            except Exception:
                pass

        frame = None
        try:
            rect = control.BoundingRectangle
            if rect is not None and rect.width() > 0 and rect.height() > 0:
                frame = CoordinateMapper.virtual_rect_to_normalized(
                    ScreenRect(
                        x=float(rect.left),
                        y=float(rect.top),
                        width=float(rect.width()),
                        height=float(rect.height()),
                    ),
                    display_geometry,
                )
        except Exception:
            pass

        children_nodes: list[UIElementNode] = []
        if depth < max_depth and counter[0] < max_nodes:
            try:
                for child in control.GetChildren():
                    if counter[0] >= max_nodes:
                        break
                    children_nodes.append(
                        self._extract_node(
                            control=child,
                            display_geometry=display_geometry,
                            depth=depth + 1,
                            max_depth=max_depth,
                            max_nodes=max_nodes,
                            counter=counter,
                        )
                    )
            except Exception:
                pass

        return UIElementNode(
            id=node_id,
            control_type=control_type,
            automation_id=automation_id,
            name=name,
            value_preview=value_preview,
            frame=frame,
            is_enabled=is_enabled,
            is_focused=is_focused,
            is_password=is_password,
            patterns=[],
            children=children_nodes,
        )

    @staticmethod
    def _clean(raw: Any, max_len: int = 80) -> str | None:
        if not isinstance(raw, str):
            return None
        s = raw.strip()
        if not s:
            return None
        return s if len(s) <= max_len else s[:max_len] + "…"
