from __future__ import annotations

import asyncio
import ctypes
import os
import subprocess
import sys
import time
from collections.abc import Awaitable, Callable

from ..core.geometry import CoordinateMapper, DisplayGeometry, ScreenRect
from ..core.models import ControlAction, KeyModifier, MouseButton, WindowSnapshot

# Win32 Virtual-Key Codes
VK_CODES: dict[str, int] = {
    **{chr(c): c - 32 for c in range(ord("a"), ord("z") + 1)},
    **{str(d): ord(str(d)) for d in range(10)},
    "return": 0x0D,
    "enter": 0x0D,
    "tab": 0x09,
    "space": 0x20,
    "backspace": 0x08,
    "delete": 0x2E,
    "del": 0x2E,
    "escape": 0x1B,
    "esc": 0x1B,
    "left": 0x25,
    "up": 0x26,
    "right": 0x27,
    "down": 0x28,
    "home": 0x24,
    "end": 0x23,
    "pageup": 0x21,
    "pagedown": 0x22,
    "f1": 0x70,
    "f2": 0x71,
    "f3": 0x72,
    "f4": 0x73,
    "f5": 0x74,
    "f6": 0x75,
    "f7": 0x76,
    "f8": 0x77,
    "f9": 0x78,
    "f10": 0x79,
    "f11": 0x7A,
    "f12": 0x7B,
    "-": 0xBD,
    "=": 0xBB,
    "[": 0xDB,
    "]": 0xDD,
    ";": 0xBA,
    "'": 0xDE,
    ",": 0xBC,
    ".": 0xBE,
    "/": 0xBF,
}

MODIFIER_VK: dict[KeyModifier, int] = {
    KeyModifier.CONTROL: 0x11,
    KeyModifier.COMMAND: 0x11,  # Map Cmd -> Ctrl seamlessly on Windows
    KeyModifier.ALT: 0x12,
    KeyModifier.OPTION: 0x12,
    KeyModifier.SHIFT: 0x10,
    KeyModifier.WIN: 0x5B,
}


def resolve_vk_code(key: str) -> int | None:
    return VK_CODES.get(key.strip().lower())


class Win32InputExecutor:
    """Executes approved atomic desktop actions on Windows using pure `ctypes` Win32 `SendInput`,
    clipboard Unicode paste (for CJK/emoji reliability), and app launching."""

    def __init__(
        self,
        on_synthetic_move: Callable[[float, float, float], Awaitable[None]] | None = None,
    ) -> None:
        self._on_synthetic_move = on_synthetic_move

    async def execute(
        self,
        action: ControlAction,
        display_geometry: DisplayGeometry,
        virtual_desktop: ScreenRect,
        uia_snapshot: WindowSnapshot | None = None,
    ) -> None:
        if action.kind in {"annotate", "clearAnnotations"}:
            return
        if action.kind == "wait":
            await asyncio.sleep(min(max(action.wait_ms, 0), 10_000) / 1000.0)
            return
        if sys.platform != "win32":
            raise RuntimeError("Win32InputExecutor requires Windows (win32) to send OS input events.")

        if action.kind == "click" and action.point is not None:
            px, py = CoordinateMapper.normalized_to_virtual_pixel(action.point, display_geometry)
            await self._click(px, py, action.button, max(1, action.click_count), virtual_desktop)
        elif action.kind == "clickElement" and action.element_id is not None:
            node = uia_snapshot.root.find_node(action.element_id) if (uia_snapshot and uia_snapshot.root) else None
            target_pt = node.frame.center if (node and node.frame) else action.point
            if target_pt is None:
                raise ValueError(f"Could not resolve UIA element '{action.element_id}' or fallback point.")
            px, py = CoordinateMapper.normalized_to_virtual_pixel(target_pt, display_geometry)
            await self._click(px, py, MouseButton.LEFT, 1, virtual_desktop)
        elif action.kind == "typeText" and action.text is not None:
            if action.use_clipboard:
                await self._paste_via_clipboard(action.text)
            else:
                self._send_unicode_text(action.text)
        elif action.kind == "keyCombo" and action.key is not None:
            self._send_key_combo(action.key, action.modifiers)
        elif action.kind == "scroll":
            if action.point is not None:
                px, py = CoordinateMapper.normalized_to_virtual_pixel(action.point, display_geometry)
                await self._move_pointer(px, py, virtual_desktop)
            self._send_scroll(action.delta_x, action.delta_y)
        elif action.kind == "openApp" and action.app_name:
            self._open_app(action.app_name)

    async def _move_pointer(self, x: int, y: int, virtual_desktop: ScreenRect) -> None:
        if self._on_synthetic_move is not None:
            await self._on_synthetic_move(float(x), float(y), time.monotonic())
        ax, ay = CoordinateMapper.virtual_pixel_to_sendinput_abs(x, y, virtual_desktop)
        MOUSEEVENTF_MOVE = 0x0001
        MOUSEEVENTF_ABSOLUTE = 0x8000
        MOUSEEVENTF_VIRTUALDESK = 0x4000
        self._send_mouse_input(ax, ay, 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK)
        await asyncio.sleep(0.025)

    async def _click(
        self,
        x: int,
        y: int,
        button: MouseButton,
        click_count: int,
        virtual_desktop: ScreenRect,
    ) -> None:
        await self._move_pointer(x, y, virtual_desktop)
        flags = {
            MouseButton.LEFT: (0x0002, 0x0004),
            MouseButton.RIGHT: (0x0008, 0x0010),
            MouseButton.MIDDLE: (0x0020, 0x0040),
        }[button]
        for idx in range(click_count):
            if self._on_synthetic_move is not None:
                await self._on_synthetic_move(float(x), float(y), time.monotonic())
            self._send_mouse_input(0, 0, 0, flags[0])
            await asyncio.sleep(0.02)
            self._send_mouse_input(0, 0, 0, flags[1])
            if idx + 1 < click_count:
                await asyncio.sleep(0.045)

    async def _paste_via_clipboard(self, text: str) -> None:
        previous = self._read_clipboard_text()
        self._write_clipboard_text(text)
        self._send_key_combo("v", (KeyModifier.CONTROL,))
        await asyncio.sleep(0.09)
        if previous is not None:
            self._write_clipboard_text(previous)

    def _send_key_combo(self, key: str, modifiers: tuple[KeyModifier, ...]) -> None:
        vk = resolve_vk_code(key)
        if vk is None:
            raise ValueError(f"Unsupported Windows virtual key: '{key}'")
        mod_vks = [MODIFIER_VK[m] for m in modifiers if m in MODIFIER_VK]
        for mvk in mod_vks:
            self._send_vk(mvk, key_up=False)
        self._send_vk(vk, key_up=False)
        self._send_vk(vk, key_up=True)
        for mvk in reversed(mod_vks):
            self._send_vk(mvk, key_up=True)

    def _send_scroll(self, delta_x: int, delta_y: int) -> None:
        MOUSEEVENTF_WHEEL = 0x0800
        MOUSEEVENTF_HWHEEL = 0x01000
        if delta_y != 0:
            self._send_mouse_input(0, 0, delta_y, MOUSEEVENTF_WHEEL)
        if delta_x != 0:
            self._send_mouse_input(0, 0, delta_x, MOUSEEVENTF_HWHEEL)

    WINDOWS_APP_ALIASES: dict[str, str] = {
        "谷歌": "chrome",
        "谷歌浏览器": "chrome",
        "浏览器": "msedge",
        "edge": "msedge",
        "邮件": "outlookmail:",
        "日历": "outlookcal:",
        "设置": "ms-settings:",
        "系统设置": "ms-settings:",
        "记事本": "notepad",
        "计算器": "calc",
        "终端": "wt",
        "命令行": "cmd",
        "资源管理器": "explorer",
        "文件资源管理器": "explorer",
        "画图": "mspaint",
        "任务管理器": "taskmgr",
    }

    @classmethod
    def resolve_app_target(cls, name: str) -> str:
        trimmed = name.strip()
        return cls.WINDOWS_APP_ALIASES.get(trimmed.lower(), trimmed)

    def _open_app(self, name: str) -> None:
        target = self.resolve_app_target(name)
        try:
            os.startfile(target)  # type: ignore[attr-defined]
        except Exception:
            subprocess.Popen(["cmd", "/c", "start", "", target], shell=False)

    # MARK: - Low-level Win32 SendInput structs

    @staticmethod
    def _send_mouse_input(dx: int, dy: int, mouse_data: int, flags: int) -> None:
        class MOUSEINPUT(ctypes.Structure):
            _fields_ = [
                ("dx", ctypes.c_long),
                ("dy", ctypes.c_long),
                ("mouseData", ctypes.c_ulong),
                ("dwFlags", ctypes.c_ulong),
                ("time", ctypes.c_ulong),
                ("dwExtraInfo", ctypes.c_size_t),
            ]

        class INPUT_UNION(ctypes.Union):
            _fields_ = [("mi", MOUSEINPUT)]

        class INPUT(ctypes.Structure):
            _fields_ = [("type", ctypes.c_ulong), ("u", INPUT_UNION)]

        inp = INPUT(
            type=0,  # INPUT_MOUSE
            u=INPUT_UNION(mi=MOUSEINPUT(dx=dx, dy=dy, mouseData=mouse_data & 0xFFFFFFFF, dwFlags=flags, time=0, dwExtraInfo=0)),
        )
        ctypes.windll.user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(INPUT))

    @staticmethod
    def _send_vk(vk: int, key_up: bool) -> None:
        KEYEVENTF_KEYUP = 0x0002

        class KEYBDINPUT(ctypes.Structure):
            _fields_ = [
                ("wVk", ctypes.c_ushort),
                ("wScan", ctypes.c_ushort),
                ("dwFlags", ctypes.c_ulong),
                ("time", ctypes.c_ulong),
                ("dwExtraInfo", ctypes.c_size_t),
            ]

        class INPUT_UNION(ctypes.Union):
            _fields_ = [("ki", KEYBDINPUT)]

        class INPUT(ctypes.Structure):
            _fields_ = [("type", ctypes.c_ulong), ("u", INPUT_UNION)]

        flags = KEYEVENTF_KEYUP if key_up else 0
        inp = INPUT(
            type=1,  # INPUT_KEYBOARD
            u=INPUT_UNION(ki=KEYBDINPUT(wVk=vk, wScan=0, dwFlags=flags, time=0, dwExtraInfo=0)),
        )
        ctypes.windll.user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(INPUT))

    @staticmethod
    def _send_unicode_text(text: str) -> None:
        KEYEVENTF_UNICODE = 0x0004
        KEYEVENTF_KEYUP = 0x0002

        class KEYBDINPUT(ctypes.Structure):
            _fields_ = [
                ("wVk", ctypes.c_ushort),
                ("wScan", ctypes.c_ushort),
                ("dwFlags", ctypes.c_ulong),
                ("time", ctypes.c_ulong),
                ("dwExtraInfo", ctypes.c_size_t),
            ]

        class INPUT_UNION(ctypes.Union):
            _fields_ = [("ki", KEYBDINPUT)]

        class INPUT(ctypes.Structure):
            _fields_ = [("type", ctypes.c_ulong), ("u", INPUT_UNION)]

        for ch in text:
            code = ord(ch)
            for flag in (KEYEVENTF_UNICODE, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP):
                inp = INPUT(
                    type=1,
                    u=INPUT_UNION(ki=KEYBDINPUT(wVk=0, wScan=code, dwFlags=flag, time=0, dwExtraInfo=0)),
                )
                ctypes.windll.user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(INPUT))

    @staticmethod
    def _read_clipboard_text() -> str | None:
        CF_UNICODETEXT = 13
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32
        if not user32.OpenClipboard(0):
            return None
        try:
            handle = user32.GetClipboardData(CF_UNICODETEXT)
            if not handle:
                return None
            ptr = kernel32.GlobalLock(handle)
            if not ptr:
                return None
            try:
                return ctypes.wstring_at(ptr)
            finally:
                kernel32.GlobalUnlock(handle)
        finally:
            user32.CloseClipboard()

    @staticmethod
    def _write_clipboard_text(text: str) -> None:
        CF_UNICODETEXT = 13
        GMEM_MOVEABLE = 0x0002
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32
        encoded = (text + "\0").encode("utf-16-le")
        if not user32.OpenClipboard(0):
            return
        try:
            user32.EmptyClipboard()
            h_mem = kernel32.GlobalAlloc(GMEM_MOVEABLE, len(encoded))
            if not h_mem:
                return
            ptr = kernel32.GlobalLock(h_mem)
            if ptr:
                ctypes.memmove(ptr, encoded, len(encoded))
                kernel32.GlobalUnlock(h_mem)
                user32.SetClipboardData(CF_UNICODETEXT, h_mem)
        finally:
            user32.CloseClipboard()
