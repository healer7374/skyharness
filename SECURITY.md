# Security Policy & Responsible Use

## Desktop Automation Safety Boundaries

SkyHarness is a voice-controlled computer-use assistant that can observe your screen and synthesize mouse and keyboard events on macOS and Windows. Although SkyHarness ships with layered built-in guardrails, **you remain responsible for supervising automated actions**:

- **Default to `Guide` mode or `Dry-Run`** when testing unfamiliar prompts, models, or workflows.
- **Human Override**: Press `Esc` twice quickly (`Double-Esc`) to trigger an immediate emergency stop, or physically move the mouse to pause automated execution.
- **Protected Credentials**: SkyHarness blocks interaction with password fields (`AXSecureTextField` on macOS, `IsPassword` UIA controls on Windows) and excludes/masks common password managers by default. Never disable these protections when handling sensitive accounts, financial transactions, or administrative prompts.
- **Third-Party Model APIs**: Screen frames and accessibility summaries captured during active sessions are transmitted to whichever model endpoint you configure (Gemini, Anthropic, OpenAI-Compatible, or your custom Base URL). Configure privacy window exclusions or local endpoints if handling confidential data.

## Reporting a Vulnerability

If you discover a security vulnerability (such as a safety-gate bypass, credential leak, or privacy-mask bypass):

1. **Do not** open a public GitHub issue with exploit details.
2. Report it privately via GitHub Security Advisories (`Security` -> `Report a vulnerability` on `healer7374/skyharness`) or email `lingyuanyasuo@gmail.com`.
3. Please include reproduction steps, affected OS (`macOS` / `Windows`), and impact assessment.

## Third-Party License Compliance Note (Windows Distribution)

SkyHarness itself is licensed under the [MIT License](LICENSE).

The optional Windows desktop UI (`windows/`, installed via `--extra desktop`) depends on **PySide6** (Qt for Python), which is licensed under **LGPL-3.0**. If you redistribute pre-built Windows binaries (e.g., via `windows/scripts/build-exe.ps1` / PyInstaller):

- Distribute in **directory / dynamic-linking mode** (the default in `build-exe.ps1`, not `--onefile` static bundling) so end users can inspect or replace the dynamically linked Qt/PySide6 libraries as required by LGPL-3.0.
- Include the PySide6 / Qt LGPL-3.0 license notice alongside redistributed binaries.
