#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Pearl - Release Packaging, Code Signing & Notarization Harness
# ==============================================================================
# Compiles Pearl.app and pearl-cli, performs inside-out hardened runtime signing,
# notarizes and staples the .app, then packages the stapled app into a .dmg
# and/or .zip, which are notarized and stapled in turn.
#
# Order of operations:
#   build -> assemble .app -> sign -> notarize+staple .app -> package DMG/ZIP
#         -> notarize+staple DMG
#
# Updates are distributed via Homebrew (Casks/pearl.rb); there is no in-app
# auto-updater.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${REPO_ROOT}/dist"
APP_NAME="Pearl"
BUNDLE_ID="ai.pearl.Pearl"
VERSION="3.3.0"
MIN_MACOS="26.0"
ENTITLEMENTS="${REPO_ROOT}/App/Pearl.entitlements"

# Defaults
SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
PACKAGE_FORMAT="dmg" # "dmg", "zip", or "both"
ADHOC=false

usage() {
    cat <<EOF
Usage: $0 [options]

Options:
  --sign <identity>        Code signing identity (e.g. "Developer ID Application: Team (XYZ)")
  --adhoc                  Perform ad-hoc signing (-) for local testing without certs
  --notary-profile <prof>  Keychain profile name for xcrun notarytool
  --dmg                    Package as .dmg (default)
  --zip                    Package as .zip
  --all-formats            Package both .dmg and .zip
  -h, --help               Show this help message

Environment:
  CODE_SIGN_IDENTITY       Default for --sign
  NOTARY_PROFILE           Default for --notary-profile

Requires macOS ${MIN_MACOS}+ and Xcode command line tools.
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sign)
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        --adhoc)
            ADHOC=true
            SIGN_IDENTITY="-"
            shift
            ;;
        --notary-profile)
            NOTARY_PROFILE="$2"
            shift 2
            ;;
        --dmg)
            PACKAGE_FORMAT="dmg"
            shift
            ;;
        --zip)
            PACKAGE_FORMAT="zip"
            shift
            ;;
        --all-formats)
            PACKAGE_FORMAT="both"
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown argument: $1"
            usage
            ;;
    esac
done

if [[ -z "${SIGN_IDENTITY}" && "${ADHOC}" == "false" ]]; then
    ADHOC=true
    SIGN_IDENTITY="-"
    echo "=============================================================================="
    echo " WARNING: No signing identity specified. Falling back to AD-HOC signing (-)."
    echo " WARNING: Ad-hoc builds are NOT notarized and will be BLOCKED by Gatekeeper on"
    echo " WARNING: other Macs. This output is only suitable for local testing."
    echo " WARNING: For distribution, pass --sign \"Developer ID Application: ...\" and"
    echo " WARNING: --notary-profile <KEYCHAIN_PROFILE>."
    echo "=============================================================================="
fi

if [[ "${ADHOC}" == "true" ]]; then
    echo "WARNING: Ad-hoc build. Gatekeeper will block this app on other Macs."
fi

echo "=============================================================================="
echo " Building Pearl v${VERSION} in Release Configuration (macOS ${MIN_MACOS}+)"
echo "=============================================================================="
cd "${REPO_ROOT}"

export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || echo /Applications/Xcode.app/Contents/Developer)}"
echo "→ Using DEVELOPER_DIR: ${DEVELOPER_DIR}"

echo "→ Compiling release binaries via SwiftPM..."
DEVELOPER_DIR="${DEVELOPER_DIR}" swift build -c release

RELEASE_BIN_DIR="${REPO_ROOT}/.build/release"
PEARL_BIN="${RELEASE_BIN_DIR}/Pearl"
CLI_BIN="${RELEASE_BIN_DIR}/pearl-cli"

if [[ ! -f "${PEARL_BIN}" ]]; then
    echo "Error: Pearl binary not found at ${PEARL_BIN}"
    exit 1
fi

if [[ ! -f "${CLI_BIN}" ]]; then
    echo "Error: pearl-cli binary not found at ${CLI_BIN}"
    exit 1
fi

echo "=============================================================================="
echo " Assembling ${APP_NAME}.app Bundle"
echo "=============================================================================="
rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}/${APP_NAME}.app/Contents/MacOS"
mkdir -p "${DIST_DIR}/${APP_NAME}.app/Contents/Helpers"
mkdir -p "${DIST_DIR}/${APP_NAME}.app/Contents/Resources"

# Copy executables
cp "${PEARL_BIN}" "${DIST_DIR}/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
cp "${CLI_BIN}" "${DIST_DIR}/${APP_NAME}.app/Contents/Helpers/pearl-cli"
chmod +x "${DIST_DIR}/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
chmod +x "${DIST_DIR}/${APP_NAME}.app/Contents/Helpers/pearl-cli"

# Neural voice: the Kokoro server and its installer ship as resources; the user runs the installer later.
cp "${SCRIPT_DIR}/pearl_tts_server.py" "${DIST_DIR}/${APP_NAME}.app/Contents/Resources/pearl_tts_server.py"
cp "${SCRIPT_DIR}/install_voice.sh" "${DIST_DIR}/${APP_NAME}.app/Contents/Resources/install_voice.sh"
chmod +x "${DIST_DIR}/${APP_NAME}.app/Contents/Resources/install_voice.sh"

# Create Info.plist
cat > "${DIST_DIR}/${APP_NAME}.app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Pearl AI. Zero telemetry. Licensed under Apache-2.0.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Pearl requires microphone access for low-latency push-to-talk voice interaction.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Pearl requires Speech Recognition to understand voice commands on device.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Pearl requires Apple Events authorization to automate desktop applications safely.</string>
    <key>NSCalendarsUsageDescription</key>
    <string>Pearl reads and creates calendar events when you ask it to manage your schedule.</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>Pearl reads and creates calendar events when you ask it to manage your schedule.</string>
    <key>NSRemindersUsageDescription</key>
    <string>Pearl reads and creates reminders when you ask it to manage your tasks.</string>
    <key>NSRemindersFullAccessUsageDescription</key>
    <string>Pearl reads and creates reminders when you ask it to manage your tasks.</string>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Ask Pearl</string>
            </dict>
            <key>NSMessage</key>
            <string>askPearl</string>
            <key>NSPortName</key>
            <string>${APP_NAME}</string>
            <key>NSSendTypes</key>
            <array>
                <string>public.file-url</string>
                <string>NSFilenamesPboardType</string>
                <string>public.plain-text</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key>
            <dict>
                <key>default</key>
                <string>Summarize with Pearl</string>
            </dict>
            <key>NSMessage</key>
            <string>summarizeWithPearl</string>
            <key>NSPortName</key>
            <string>${APP_NAME}</string>
            <key>NSSendTypes</key>
            <array>
                <string>public.file-url</string>
                <string>NSFilenamesPboardType</string>
                <string>public.plain-text</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Create PkgInfo
echo -n "APPL????" > "${DIST_DIR}/${APP_NAME}.app/Contents/PkgInfo"

echo "=============================================================================="
echo " Code Signing (Inside-Out Hardened Runtime)"
echo "=============================================================================="
APP_PATH="${DIST_DIR}/${APP_NAME}.app"
CLI_PATH="${APP_PATH}/Contents/Helpers/pearl-cli"
MACOS_BIN="${APP_PATH}/Contents/MacOS/${APP_NAME}"

SIGN_ARGS=("--force")
if [[ "${ADHOC}" == "true" ]]; then
    SIGN_ARGS+=("--sign" "-")
    echo "→ Signing ad-hoc (-)"
else
    SIGN_ARGS+=("--sign" "${SIGN_IDENTITY}" "--options" "runtime" "--timestamp")
    echo "→ Signing with Developer ID: ${SIGN_IDENTITY}"
fi

# 1. Sign helper binary (inside-out)
echo "→ [1/3] Signing helper pearl-cli..."
codesign "${SIGN_ARGS[@]}" "${CLI_PATH}"

# 2. Sign main binary with entitlements
echo "→ [2/3] Signing main binary with entitlements..."
codesign "${SIGN_ARGS[@]}" --entitlements "${ENTITLEMENTS}" "${MACOS_BIN}"

# 3. Sign outer application bundle
echo "→ [3/3] Signing outer ${APP_NAME}.app bundle..."
codesign "${SIGN_ARGS[@]}" --entitlements "${ENTITLEMENTS}" "${APP_PATH}"

echo "→ Verifying bundle code signature..."
codesign --verify --deep --strict --verbose=2 "${APP_PATH}"

echo "=============================================================================="
echo " Gatekeeper Pre-Check (spctl, informational)"
echo "=============================================================================="
# Before notarization a Developer ID build is expected to be rejected
# ("Unnotarized Developer ID"), and ad-hoc builds always are. Report only.
spctl -a -vv -t exec "${APP_PATH}" 2>&1 || echo "→ Gatekeeper rejected the pre-notarization build (expected until notarized)."

NOTARIZE=false
if [[ -n "${NOTARY_PROFILE}" && "${ADHOC}" == "false" ]]; then
    NOTARIZE=true
fi

if [[ "${NOTARIZE}" == "true" ]]; then
    echo "=============================================================================="
    echo " Notarizing & Stapling the .app (before packaging)"
    echo "=============================================================================="
    NOTARY_SUBMIT_ZIP="${DIST_DIR}/${APP_NAME}-notary-submit.zip"
    ditto -c -k --keepParent "${APP_PATH}" "${NOTARY_SUBMIT_ZIP}"

    echo "→ Submitting ${APP_NAME}.app to Apple Notary Service..."
    xcrun notarytool submit "${NOTARY_SUBMIT_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait
    rm -f "${NOTARY_SUBMIT_ZIP}"

    echo "→ Stapling ticket to ${APP_NAME}.app..."
    xcrun stapler staple "${APP_PATH}"
    xcrun stapler validate "${APP_PATH}"

    echo "→ Gatekeeper assessment after notarization and stapling:"
    spctl -a -vv -t exec "${APP_PATH}"
    echo "✓ App notarization & stapling complete!"
fi

echo "=============================================================================="
echo " Packaging Release Artifacts"
echo "=============================================================================="
DMG_PATH="${DIST_DIR}/${APP_NAME}-${VERSION}.dmg"
ZIP_PATH="${DIST_DIR}/${APP_NAME}-${VERSION}.zip"

if [[ "${PACKAGE_FORMAT}" == "dmg" || "${PACKAGE_FORMAT}" == "both" ]]; then
    echo "→ Creating standalone DMG: ${DMG_PATH}"
    hdiutil create -volname "${APP_NAME}" \
                   -srcfolder "${APP_PATH}" \
                   -ov \
                   -format UDZO \
                   "${DMG_PATH}"
    echo "✓ DMG created successfully ($(du -h "${DMG_PATH}" | cut -f1))"
fi

if [[ "${PACKAGE_FORMAT}" == "zip" || "${PACKAGE_FORMAT}" == "both" ]]; then
    echo "→ Creating standalone ZIP: ${ZIP_PATH}"
    ditto -c -k --keepParent "${APP_PATH}" "${ZIP_PATH}"
    echo "✓ ZIP created successfully ($(du -h "${ZIP_PATH}" | cut -f1))"
fi

echo "=============================================================================="
echo " Notarizing & Stapling the DMG"
echo "=============================================================================="
if [[ "${NOTARIZE}" == "true" ]]; then
    if [[ -f "${DMG_PATH}" ]]; then
        echo "→ Submitting ${DMG_PATH} to Apple Notary Service..."
        xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait

        echo "→ Stapling ticket to DMG..."
        xcrun stapler staple "${DMG_PATH}"
        xcrun stapler validate "${DMG_PATH}"
        echo "✓ DMG notarization & stapling complete!"
    else
        echo "Notice: No DMG was requested (--zip); the notarized, stapled .app is packaged in the ZIP."
    fi
else
    echo "WARNING: Skipping notarization (no --notary-profile provided or --adhoc specified)."
    echo "WARNING: Artifacts are NOT notarized and will be blocked by Gatekeeper on other Macs."
    echo "To notarize, supply credentials via --notary-profile <KEYCHAIN_PROFILE>."
fi

echo "=============================================================================="
echo " Release Build Complete!"
echo " Location: ${DIST_DIR}"
ls -lh "${DIST_DIR}"
echo "=============================================================================="
