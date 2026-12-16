# SkyHarness for Windows

Native-integrated Windows edition of **SkyHarness**, sharing 1:1 architecture, `[0, 1000]` normalized coordinates, layered safety guardrails, Gemini Live + 3 pluggable Worker backends, and cross-compatible JSONL `events.jsonl` traces with the macOS Swift edition.

## Windows Native Capabilities
- **Per-Monitor V2 DPI Awareness**: `SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)` aligns `mss`, UI Automation, Win32 `SendInput`, and PySide6 across mixed-DPI multi-monitor setups.
- **Zero Self-Capture Loops**: Both the full-screen transparent click-through overlay canvas and the Floating Capsule HUD call Win32 `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (Windows 10 2004+ / Windows 11).
- **Local Privacy Window Masking**: Before any captured frame leaves the machine, visible windows belonging to blacklisted processes (`1Password.exe`, `Bitwarden.exe`, `KeePassXC.exe`, `CredentialUIBroker.exe`, `SecHealthUI.exe`) are masked locally in pixel space.
- **Windows UI Automation (`uiautomation`)**: Inspects foreground control trees and focused controls while strictly skipping `IsPassword == True` controls.
- **Pure `ctypes` Win32 `SendInput`**: Virtual-desktop absolute pointer moves, clicks, wheel scrolling, shortcuts, and Unicode clipboard paste (reliable for CJK/emoji).
- **Hotkeys & Interruption**: `Ctrl+Space` toggles live session, hold `Right Alt` for Push-to-Talk, double-`Esc` triggers global emergency stop, physical mouse grab pauses execution.

## Quick Start on Windows 10/11

```powershell
cd windows
uv sync --extra desktop --extra windows --extra dev

# Run full unit test suite
uv run pytest

# Launch Control Center + Floating HUD + System Tray
uv run skyharness-win

# Inspect or benchmark recorded session traces
uv run skyharness-eval-win check-config
uv run skyharness-eval-win list
uv run skyharness-eval-win bench <session-dir> --provider gemini
```

## Packaging `.exe`

```powershell
cd windows
.\scripts\build-exe.ps1
```

Outputs `windows\dist\SkyHarnessWin\SkyHarnessWin.exe`.

> **Tip (Acoustic Echo Cancellation on Windows):** For the smoothest hands-free barge-in experience without headphones, enable Windows Audio Enhancements / Echo Cancellation in your microphone's Windows Sound settings, or switch to Push-to-Talk (`Right Alt`).
