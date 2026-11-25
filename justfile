# OpenMEAT shortcuts. `just` is the primary local interface; the Makefile
# keeps the same flows for compatibility. No secrets live here — signing
# stays in git-ignored Config/Signing.local.xcconfig, App Store upload
# credentials come from the environment (see `just release`).
#
# Usage: `just` (list), `just test`, `just device`, `just release`.

set dotenv-load := false

sim := env_var_or_default("SIM", "iPhone 17 Pro")
os := env_var_or_default("OS", "26.4")
package := "Packages/OpenMEATKit"
archive := "build/OpenMEAT.xcarchive"
ipa_dir := "build/export"

# List all recipes.
default:
    @just --list

# Regenerate OpenMEAT.xcodeproj from project.yml (needs `brew install xcodegen`).
generate:
    xcodegen generate

# Build the app for the simulator (no signing).
build: generate
    xcodebuild -project OpenMEAT.xcodeproj -scheme OpenMEAT \
        -destination 'platform=iOS Simulator,name={{sim}},OS={{os}}' \
        -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build

# Everything: package tests + app unit tests + UI tests.
test: test-package test-app

# All package unit + hermetic integration tests on macOS (fast, no simulator).
test-package:
    swift test --package-path {{package}}

# Fast subset: cloud client, domain, and session unit tests.
test-unit:
    swift test --package-path {{package}} --filter 'ThermoWorksCloudTests|CookCoreTests|CookSessionTests'

# Hermetic integration tests (stubbed HTTP + simulator).
test-integration:
    swift test --package-path {{package}} --filter IntegrationTests

# Read-only smoke test against the real cloud. Needs THERMOWORKS_API_KEY.
test-live:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -z "${THERMOWORKS_API_KEY:-}" ]]; then
        echo "Set THERMOWORKS_API_KEY to a read-only ThermoWorks Integrations key." >&2
        exit 1
    fi
    swift test --package-path {{package}} --filter LiveCloudSmokeTests

# App unit tests on the simulator.
test-app: generate
    xcodebuild -project OpenMEAT.xcodeproj -scheme OpenMEAT \
        -destination 'platform=iOS Simulator,name={{sim}},OS={{os}}' \
        -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO test -only-testing:OpenMEATTests

# UI tests on the simulator (demo mode, no account).
test-ui: generate
    xcodebuild -project OpenMEAT.xcodeproj -scheme OpenMEAT \
        -destination 'platform=iOS Simulator,name={{sim}},OS={{os}}' \
        -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO test -only-testing:OpenMEATUITests

# Capture App Store screenshots on a 6.9" simulator into /tmp/openmeat-shots.
# Uses demo mode (no account); skipped in normal `just test-ui` runs.
screenshots: generate
    #!/usr/bin/env bash
    set -euo pipefail
    device="$(xcrun simctl list devices available 2>/dev/null | grep 'iPhone 17 Pro Max' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')"
    if [[ -z "${device:-}" ]]; then echo "No iPhone 17 Pro Max simulator found." >&2; exit 1; fi
    xcrun simctl boot "${device}" 2>/dev/null || true
    xcrun simctl status_bar "${device}" override --time "9:41" --dataNetwork wifi \
        --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 \
        --batteryState charged --batteryLevel 100
    rm -rf /tmp/openmeat-shots /tmp/openmeat-shots-enabled
    mkdir -p /tmp/openmeat-shots
    touch /tmp/openmeat-shots-enabled
    trap 'rm -f /tmp/openmeat-shots-enabled' EXIT
    xcodebuild -project OpenMEAT.xcodeproj \
        -scheme OpenMEAT -destination "id=${device}" -derivedDataPath build/DerivedData \
        CODE_SIGNING_ALLOWED=NO test -only-testing:OpenMEATUITests/ScreenshotTests
    xcrun simctl status_bar "${device}" clear
    ls -la /tmp/openmeat-shots

# Install and launch a Debug build on the paired iPhone (needs Config/Signing.local.xcconfig).
device *args: generate
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ $# -gt 0 ]]; then
        device="$1"
    else
        device="$(xcrun devicectl list devices 2>/dev/null | awk '/(available \(paired\)|connected)/ && /iPhone/ && /physical/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) {print $i; exit}}')"
    fi
    if [[ -z "${device:-}" ]]; then echo "No paired iPhone found; pass DEVICE=<udid>." >&2; exit 1; fi
    xcodebuild -project OpenMEAT.xcodeproj -scheme OpenMEAT -configuration Debug \
        -destination "id=${device}" -derivedDataPath build/DeviceData \
        -allowProvisioningUpdates build
    app="build/DeviceData/Build/Products/Debug-iphoneos/OpenMEAT.app"
    xcrun devicectl device install app --device "${device}" "${app}"
    id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${app}/Info.plist")
    xcrun devicectl device process launch --device "${device}" "${id}"

# Archive a Release build for the App Store.
archive: generate
    xcodebuild -project OpenMEAT.xcodeproj -scheme OpenMEAT -configuration Release \
        -destination 'generic/platform=iOS' -archivePath {{archive}} \
        -allowProvisioningUpdates archive

# Export the Release archive to an .ipa (app-store, automatic signing).
ipa: archive
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p {{ipa_dir}}
    team="$(grep -E '^DEVELOPMENT_TEAM[[:space:]]*=' Config/Signing.local.xcconfig 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)"
    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        echo '<plist version="1.0"><dict>'
        echo '  <key>method</key><string>app-store</string>'
        echo '  <key>signingStyle</key><string>automatic</string>'
        if [[ -n "${team:-}" ]]; then echo "  <key>teamID</key><string>${team}</string>"; fi
        echo '  <key>uploadSymbols</key><true/>'
        echo '</dict></plist>'
    } > build/ExportOptions.plist
    xcodebuild -exportArchive -archivePath {{archive}} -exportPath {{ipa_dir}} \
        -exportOptionsPlist build/ExportOptions.plist -allowProvisioningUpdates

# Archive, export, and upload to App Store Connect (TestFlight).
# Needs: APP_STORE_CONNECT_API_KEY_ID and APP_STORE_CONNECT_ISSUER_ID in the
# environment, plus ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 on this Mac.
# The .p8 and key IDs are never committed (see .gitignore).
release: ipa
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -z "${APP_STORE_CONNECT_API_KEY_ID:-}" || -z "${APP_STORE_CONNECT_ISSUER_ID:-}" ]]; then
        echo "Set APP_STORE_CONNECT_API_KEY_ID and APP_STORE_CONNECT_ISSUER_ID, and place the .p8 in ~/.appstoreconnect/private_keys/." >&2
        exit 1
    fi
    ipa="$(ls -t {{ipa_dir}}/*.ipa | head -1)"
    xcrun altool --upload-app -f "${ipa}" -t ios \
        --apiKey "${APP_STORE_CONNECT_API_KEY_ID}" --apiIssuer "${APP_STORE_CONNECT_ISSUER_ID}"
