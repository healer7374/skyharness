# SkyHarness

A lightweight, dual-brain real-time voice-controlled desktop assistant and evaluation harness for **macOS** (pure Swift) and **Windows** (Python + PySide6 + Win32 UIAutomation/SendInput).

## Highlights
- **Fast / Slow Dual-Brain Architecture**: Real-time **Gemini Live API** voice + screen stream handles low-latency conversation, visual guidance (`Guide` mode), barge-in interruption, and single-step Fast Path actions; complex multi-step workflows run in an asynchronous background **Worker** (`Gemini`, `Anthropic Claude`, or `OpenAI-Compatible` with custom Base URLs).
- **Structure-First + Vision Fallback**: Prefers native Accessibility trees (`AXUIElement` on macOS, `UIAutomation` on Windows) and falls back to `[0, 1000]` normalized visual coordinates.
- **Layered Safety & Privacy**: Guide/Dry-Run visual downgrade, hard block on password fields (`AXSecureTextField` / UIA `IsPassword`) and password managers, high-risk action confirmation (voice or HUD button), physical mouse takeover pause, double-`Esc` emergency stop, and capture self-exclusion (`SCContentFilter` + `sharingType = .none` on macOS; `WDA_EXCLUDEFROMCAPTURE` + local privacy window masking on Windows).
- **Cross-Platform Harness & Traces**: macOS and Windows write identical JSONL `events.jsonl` session traces and snapshot formats, inspectable in the built-in Trace Inspector UI or benchmarked offline via CLI.

## Repository Layout
- `Package.swift`, `Sources/`, `Tests/`, `scripts/bundle-app.sh` — **macOS pure Swift edition** (`SkyHarness.app` + `skyharness-eval`)
- `windows/` — **Windows edition** (`skyharness-win` + `skyharness-eval-win` + `windows/scripts/build-exe.ps1`)
- `DESIGN.md` — Full architecture, contracts, and milestone roadmap

## Quick Commands

### macOS
```bash
swift test
./scripts/bundle-app.sh --debug
open dist/SkyHarness.app
swift run skyharness-eval check-config
```

### Windows
```powershell
cd windows
uv sync --extra desktop --extra windows --extra dev
uv run pytest
uv run skyharness-win
```

## Security & License
- **License**: Released under the [MIT License](LICENSE) (`Copyright (c) 2026 healer7374`). Note that the optional Windows desktop UI uses PySide6 (`LGPL-3.0`); see [SECURITY.md](SECURITY.md) for binary redistribution notes.
- **Safety Notice**: SkyHarness can synthesize desktop input when `Act` mode is enabled. Always test new models/prompts in `Guide` or `Dry-Run` mode first and review [SECURITY.md](SECURITY.md).

