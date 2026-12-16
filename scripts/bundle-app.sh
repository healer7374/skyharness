#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
  BUILD_CONFIG="debug"
fi

APP_NAME="SkyHarness"
BUNDLE_ID="${SKYHARNESS_BUNDLE_ID:-com.skyharness.app}"
OUT_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${OUT_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

echo "==> Building SkyApp (${BUILD_CONFIG})..."
cd "${ROOT_DIR}"
swift build -c "${BUILD_CONFIG}" --product SkyApp

BIN_PATH="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/SkyApp"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: built binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>SkyHarness uses the microphone for real-time voice control with hardware echo cancellation.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SkyHarness captures your screen (excluding privacy-protected apps) so the AI assistant can see and guide or operate your desktop.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SkyHarness uses Accessibility and system events to launch apps and assist with desktop actions.</string>
</dict>
</plist>
EOF

SIGN_IDENTITY="${SKYHARNESS_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
  # Prefer a stable local Apple Development or SkyHarness Local Dev identity so macOS
  # TCC permissions (Accessibility / Screen Recording / Microphone) persist across rebuilds.
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "SkyHarness Local Dev"; then
    SIGN_IDENTITY="SkyHarness Local Dev"
  else
    APPLE_DEV_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"Apple Development: /Apple Development: /p' | sed 's/".*//' | head -n 1 || true)"
    if [[ -n "${APPLE_DEV_ID}" ]]; then
      SIGN_IDENTITY="${APPLE_DEV_ID}"
    fi
  fi
fi

if [[ -n "${SIGN_IDENTITY}" ]]; then
  echo "==> Signing with stable identity: ${SIGN_IDENTITY}"
  codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
else
  echo "==> Signing ad-hoc (-). Tip: create a local 'SkyHarness Local Dev' code-signing cert in Keychain Access or export SKYHARNESS_SIGN_IDENTITY so macOS TCC permissions persist across rebuilds."
  codesign --force --deep --sign - "${APP_BUNDLE}"
fi

echo "==> Done: ${APP_BUNDLE}"
