# SkyHarness Architecture & Design Specification

SkyHarness is a lightweight, native macOS voice-controlled computer-use assistant and evaluation harness built in pure Swift. Inspired by real-time multimodal desktop agents (such as OpenAI Skydive) and open-source macOS agents, SkyHarness combines low-latency live voice + screen streaming with deterministic macOS Accessibility control, visual fallback grounding, strict safety guardrails, and reproducible local session tracing.

---

## 1. Design Principles

1. **Native macOS First**: Built directly on Swift 6, SwiftUI, AppKit, `ScreenCaptureKit`, `AVAudioEngine`, `AXUIElement`, and `CGEvent` with zero external runtime dependencies.
2. **Dual-Brain Fast/Slow Routing**:
   - **Fast Path (Realtime Front-End)**: Low-latency bidirectional voice + video streaming (v1: **Gemini Live API**, abstracted behind `RealtimeSessionProvider`) handles natural conversation, barge-in interruption, screen guidance annotations, and instant atomic actions.
   - **Slow Path (Pluggable Worker Back-End)**: Multi-step tasks are dispatched asynchronously to a pluggable `WorkerModelProvider` (`Gemini`, `Anthropic Claude`, `OpenAI-Compatible`) executing an `Observe (AX + Screen) -> Act -> Verify` loop, streaming progress back to the live voice layer and accepting mid-flight voice redirection or cancellation.
3. **Structure First, Vision Fallback**: Prefer macOS Accessibility Tree (`AXUIElement`) inspection and native system primitives (app switching, shortcuts, clipboard paste) over blind pixel guessing; fall back to high-resolution screenshot grounding in unified `[0, 1000]` normalized coordinates for WebViews, Canvas, Electron, or unlabeled UI.
4. **Human Always in Control**: Hardware-AEC voice barge-in, physical mouse takeover detection, global double-`Esc` emergency stop, confirmation gates for high-risk actions, `AXSecureTextField` exclusion, and native `ScreenCaptureKit` privacy window exclusion.
5. **Observable & Evaluable Harness**: Structured local JSONL session traces (events, AX/screen snapshot references, action coordinates, stage latencies) enable step-by-step replay debugging and offline model benchmarking via `SkyEvalCLI`.

---

## 2. System Architecture

```mermaid
flowchart TB
    subgraph UI["SkyApp + SkyOverlay"]
        HUD["Floating Capsule HUD\n(Status / Subtitles / Mode Toggle)"]
        Canvas["Click-Through Annotation Canvas\n(NSPanel, Excluded from ScreenCapture)"]
        MenuBar["Menu Bar & Global Hotkeys\n(Session Toggle / PTT / Double-Esc)"]
        DebugUI["Session Trace & Replay Inspector"]
    end

    subgraph Realtime["Fast Path: SkyLive"]
        Audio["AVAudioEngine + Voice Processing AEC"]
        LiveClient["RealtimeSessionProvider\n(v1: Gemini Live WebSocket)"]
    end

    subgraph Core["SkyCore (Domain, Routing & Safety)"]
        Router["Fast / Slow Action Router"]
        Safety["SafetyPolicyEngine\n(Risk Classifier, Confirmation Gate, Dry-Run)"]
        Coords["CoordinateMapper\n([0, 1000] <-> Retina / Multi-Display)"]
        Creds["Keychain + Env Credential Store"]
    end

    subgraph Execution["Observation & Control"]
        Vision["SkyVision\n(ScreenCaptureKit + Privacy Shield)"]
        Control["SkyControl\n(AXUIElement Tree + CGEvent + Takeover Monitor)"]
    end

    subgraph Worker["Slow Path: SkyWorker"]
        Loop["Async Task Runner\n(Observe -> Act -> Verify)"]
        Providers["WorkerModelProvider\n(Gemini / Claude / OpenAI-Compatible)"]
    end

    subgraph Harness["SkyTrace + SkyEvalCLI"]
        Trace["JSONL Trace Recorder & Snapshot Store"]
        CLI["SkyEvalCLI (Offline Model Benchmark)"]
    end

    Audio <--> LiveClient
    Vision --> LiveClient
    LiveClient --> Router
    Router --> Safety
    Safety --> Control
    Safety --> Canvas
    Router --> Loop
    Loop <--> Providers
    Loop --> Vision
    Loop --> Safety
    Loop -- "Progress / Confirmation" --> LiveClient
    Router --> Trace
    Loop --> Trace
    Trace --> DebugUI
    Trace --> CLI
```

---

## 3. SwiftPM Module Boundaries

All code lives in a modular SwiftPM package (`Package.swift`) with a packaging script (`scripts/bundle-app.sh`) that produces a stably signed `SkyHarness.app` bundle for macOS TCC permissions (Screen Recording, Accessibility, Microphone).

| Module | Type | Responsibilities |
| :--- | :--- | :--- |
| **`SkyCore`** | Library | Domain types (`NormalizedPoint`, `NormalizedRect`, `DisplayGeometry`, `ControlAction`, `AnnotationItem`, `OperatingMode`, `TaskStatus`), `CoordinateMapper`, `SafetyPolicyEngine`, provider & tool protocols (`RealtimeSessionProvider`, `WorkerModelProvider`, `ToolProvider`), configuration & Keychain/env credentials. |
| **`SkyVision`** | Library | `ScreenCaptureKit` frame streaming & on-demand snapshots, display/single-window selection, native `exceptingWindows` exclusion of SkyHarness overlay windows and user privacy blacklist apps (e.g., 1Password, Keychain Access). |
| **`SkyControl`** | Library | `AXUIElement` frontmost-window tree extraction (with depth/node budgets and `AXSecureTextField` detection), `CGEvent` mouse/keyboard/scroll/shortcut/clipboard primitives, app launching/activation, global double-`Esc` emergency stop, and physical mouse takeover monitor. |
| **`SkyOverlay`** | Library | Click-through transparent full-screen `NSPanel` canvas (`sharingType = .none`, `ignoresMouseEvents = true`) rendering highlight boxes, arrows, labels, and click ripples; floating capsule HUD showing voice state, live subtitles, Act/Guide toggle, and confirmation controls. |
| **`SkyLive`** | Library | `AVAudioEngine` bidirectional PCM audio with hardware acoustic echo cancellation (`setVoiceProcessingEnabled(true)`), session toggle & Push-to-Talk state machine, and Gemini Live WebSocket protocol client with barge-in and tool-call bridging. |
| **`SkyWorker`** | Library | Asynchronous multi-step task runner (`Observe -> Act -> Verify`), mid-flight user redirection/cancellation queue, and pluggable adapters for Gemini, Anthropic Claude, and OpenAI-Compatible endpoints (all supporting custom Base URLs). |
| **`SkyTrace`** | Library | Structured JSONL trace recorder, local frame/AX snapshot storage, redaction helpers, latency breakdown records, and replay loader. |
| **`SkyApp`** | Executable | macOS menu bar app lifecycle, onboarding & TCC permission wizard, global hotkeys, settings UI, and interactive trace inspector window. |
| **`SkyEvalCLI`** | Executable | Command-line harness tool to replay recorded trace snapshots against multiple `WorkerModelProvider` backends and score action accuracy & latency. |

---

## 4. Key Engineering Contracts

### 4.1 Coordinate System (`SkyCore.CoordinateMapper`)
- All model-facing coordinates use unified `[0, 1000]` normalized coordinates (`0` = top/left edge of the captured display or window, `1000` = bottom/right edge), matching Gemini vision native coordinates and keeping traces resolution-independent.
- `CoordinateMapper` translates `[0, 1000]` into:
  - **Global macOS Screen Points (Top-Left Origin)** for `CGEvent` and `AXUIElement`.
  - **AppKit Overlay Points (Bottom-Left Origin)** for `NSWindow`/`NSPanel` SwiftUI rendering across multi-display and Retina configurations.

### 4.2 Operating Modes
- **Guide Mode (`guide`)**: Voice + live screen observation + overlay annotations (`highlight`, `arrow`, `label`, `clear`). All input-mutating actions (`click`, `type`, `keyCombo`, `scroll`) are strictly blocked by `SafetyPolicyEngine` and automatically downgraded to visual highlights.
- **Act Mode (`act`)**: Full execution subject to `SafetyPolicyEngine` risk tiers and optional `dryRun` mode (which highlights intended targets without posting `CGEvent`s).

### 4.3 Layered Safety & Privacy Policy (`SkyCore.SafetyPolicyEngine`)
1. **Hard Blocks**:
   - Never click or type into `AXSecureTextField` (password fields).
   - Never execute mutating GUI actions while in `guide` mode or when `dryRun` is enabled.
   - Never execute mutating actions while emergency stop or physical mouse takeover lock is active.
2. **Confirmation Gate (Voice "Confirm / Cancel" or HUD Button)**:
   - Any action targeting elements or intents matching high-risk categories: sending messages/emails, payments/checkout/purchases, file deletion/trash emptying, security/privacy system settings, or arbitrary terminal execution (reserved for future plugins).
3. **Privacy Shield (`SkyVision`)**:
   - Excludes SkyHarness's own overlay/HUD windows from every capture stream to eliminate self-observation feedback loops.
   - Excludes configurable privacy-blacklisted bundle IDs (defaults include 1Password, Apple Passwords, Keychain Access, Bitwarden) directly in `SCContentFilter(display:excludingApplications:exceptingWindows:)` so sensitive pixels never leave the machine.
   - Supports switching capture scope between active/selected display and a single pinned window.

### 4.4 Interruption & Human Takeover
- **Voice Barge-In**: `AVAudioEngine` Voice Processing AEC allows interrupting AI speech mid-sentence without feedback triggers.
- **Physical Mouse Takeover**: While SkyHarness is actively executing a sequence, a background `CGEvent` / global mouse-move monitor detects unscripted physical pointer movement exceeding a threshold (e.g., 48pt outside synthetic event windows) and immediately pauses execution, yielding control back to the user.
- **Emergency Stop**: Pressing `Esc` twice within `450ms` globally cancels the active fast/slow execution queue and clears active overlay highlights.

### 4.5 Credentials & Custom Endpoints
- Stored securely in macOS Keychain (`com.skyharness.credentials`), with environment-variable overrides (`GEMINI_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`) for headless CLI / `SkyEvalCLI` runs.
- Each provider supports optional custom `baseURL` and model ID overrides so users can connect official APIs, OpenRouter, enterprise gateways, or local Ollama / LM Studio servers.

---

## 5. Phased Implementation Roadmap

### Milestone 1 (M1) — Foundation & Native macOS Core *(Current Target)*
- [x] Architecture & module contract specification (`DESIGN.md`)
- [ ] SwiftPM multi-module package (`Package.swift`) across all 9 targets
- [ ] `SkyCore`: Domain types, `CoordinateMapper`, `SafetyPolicyEngine`, Provider/Tool protocols, config & Keychain/env store
- [ ] `SkyVision`: `ScreenCaptureKit` display/window discovery, frame snapshotter, privacy blacklist + self-exclusion filter
- [ ] `SkyControl`: `AXUIElement` tree inspector (with secure-field flagging), `CGEvent` click/type/shortcut/scroll/clipboard executor, app launcher, double-`Esc` emergency stop & physical mouse takeover guard
- [ ] `SkyOverlay`: Click-through full-screen transparent annotation canvas (`highlight`, `arrow`, `label`, `ripple`) + floating capsule HUD
- [ ] `SkyTrace`, `SkyLive`, `SkyWorker` initial contracts & testable scaffolds
- [ ] `SkyApp` menu bar shell (TCC permission dashboard, M1 native self-test controls for screen capture / AX tree / overlay annotations / safety gate) + `SkyEvalCLI` stub + `scripts/bundle-app.sh`
- [ ] Unit test suite (`swift test`) covering coordinate conversion, safety policy, emergency stop detection, trace JSONL round-trips, and bundle verification

### Milestone 2 (M2) — Live Voice + Guide & Fast Path Loop
- `AVAudioEngine` bidirectional PCM16 streaming with Voice Processing AEC
- Full Gemini Live WebSocket client (`setup`, audio chunks, throttled JPEG screen frames, `interrupted` barge-in, tool-call responses)
- Global session hotkey (`Control+Space`) + Push-to-Talk mode + live HUD subtitles
- End-to-end **Guide Mode** (voice -> draw highlight/arrows on screen) and **Fast Path Act Mode** (voice -> AX/visual single-step action)

### Milestone 3 (M3) — Async Worker & Confirmation Gate
- `dispatch_task` async `Observe -> Act -> Verify` runner with mid-flight voice redirection & cancellation
- Complete HTTP/streaming adapters for Gemini, Anthropic Claude, and OpenAI-Compatible backends
- Voice + HUD button confirmation gate for high-risk actions and Dry-Run preview workflow

### Milestone 4 (M4) — Trace Replay UI & Offline Harness Evaluation
- [x] Full snapshot + AX tree + latency trace persistence and redaction
- [x] Built-in Trace Inspector window (timeline scrubbing, overlay coordinate replay)
- [x] `SkyEvalCLI` benchmark runner comparing grounding accuracy and latency across models

---

## 6. Windows Edition Architecture (`windows/`)

The Windows edition (`windows/`, Python `>=3.11` managed with `uv`) implements 1:1 architectural parity with the macOS Swift edition and shares identical `[0, 1000]` coordinates, `SafetyPolicyEngine` rules, Gemini Live tool contracts, 3 pluggable Worker adapters, and cross-compatible JSONL `events.jsonl` traces:

| Capability | macOS Implementation (`Sources/`) | Windows Implementation (`windows/src/skyharness_win/`) |
| :--- | :--- | :--- |
| **Screen Capture** | `ScreenCaptureKit` (`SCScreenshotManager`) | `mss` + `SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)` |
| **Self-Capture Exclusion** | `NSPanel.sharingType = .none` + `SCContentFilter` | Win32 `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` |
| **Privacy Blacklist** | Native `SCContentFilter(excludingApplications:)` | Win32 `EnumWindows` + local pixel masking before JPEG encode |
| **Accessibility Tree** | `AXUIElement` (`AXSecureTextField` redacted) | Windows UI Automation (`uiautomation`, `IsPassword` redacted) |
| **Input Execution** | `CGEvent` + `NSPasteboard` | Pure `ctypes` Win32 `SendInput` (`MOUSEEVENTF_VIRTUALDESK`) + Win32 Clipboard |
| **Transparent Overlay & HUD** | SwiftUI + click-through `NSPanel` | PySide6 click-through `QWidget` + frameless `FloatingHUDWindow` + System Tray |
| **Global Hotkeys** | Carbon `⌃Space` + Right `Option` + Double `Esc` | `pynput` `Ctrl+Space` + Right `Alt` + Double `Esc` + Mouse Takeover |
| **Credentials** | macOS Keychain + Env overrides | Windows Credential Manager (`keyring`) + Env overrides |
| **Packaging** | `scripts/bundle-app.sh` -> `SkyHarness.app` | `windows/scripts/build-exe.ps1` -> `SkyHarnessWin.exe` |

