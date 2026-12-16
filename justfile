# OpenMEAT shortcuts. `just` is the primary local interface; the Makefile
# keeps the same flows for compatibility. No secrets live here — signing
# stays in git-ignored Config/Signing.local.xcconfig, App Store upload
# credentials in git-ignored Config/AppStoreConnect.env (see `just release`).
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

# Uses demo mode (no account); skipped in normal `just test-ui` runs.
# Capture App Store screenshots on a 6.9" simulator into docs/screenshots.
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
    cp /tmp/openmeat-shots/*.png docs/screenshots/
    ls -la docs/screenshots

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

# The build number is a timestamp, so it always increases.
# Archive a Release build for the App Store.
archive: generate
    #!/usr/bin/env bash
    set -euo pipefail
    auth=()
    if [[ -f Config/AppStoreConnect.env ]]; then
        source Config/AppStoreConnect.env
        auth=(-authenticationKeyPath "${ASC_KEY_PATH}" -authenticationKeyID "${ASC_KEY_ID}" -authenticationKeyIssuerID "${ASC_ISSUER_ID}")
    fi
    build="$(date +%y%m%d%H%M)"
    rm -rf {{archive}}
    xcodebuild -quiet -project OpenMEAT.xcodeproj -scheme OpenMEAT -configuration Release \
        -destination 'generic/platform=iOS' -archivePath {{archive}} \
        -allowProvisioningUpdates "${auth[@]}" CURRENT_PROJECT_VERSION="${build}" archive
    echo "Archived build ${build}."

# Needs Config/Signing.local.xcconfig, plus Config/AppStoreConnect.env (git-ignored: ASC_KEY_ID,
# ASC_ISSUER_ID, ASC_KEY_PATH to the .p8) or an Apple ID signed in to Xcode.
# Archive, sign and upload to App Store Connect (`just release export` keeps a local .ipa instead).
# Signs manually with the local iPhone Distribution cert and the App Store profiles named below
# (the API key can't use cloud-managed certificates); recreate them in the portal if they expire.
release destination="upload": archive
    #!/usr/bin/env bash
    set -euo pipefail
    team="$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Config/Signing.local.xcconfig 2>/dev/null | tr -d '[:space:]')"
    [[ -n "${team}" ]] || { echo "Set DEVELOPMENT_TEAM in Config/Signing.local.xcconfig" >&2; exit 1; }
    auth=()
    if [[ -f Config/AppStoreConnect.env ]]; then
        source Config/AppStoreConnect.env
        auth=(-authenticationKeyPath "${ASC_KEY_PATH}" -authenticationKeyID "${ASC_KEY_ID}" -authenticationKeyIssuerID "${ASC_ISSUER_ID}")
    fi
    build="$(/usr/libexec/PlistBuddy -c 'Print ApplicationProperties:CFBundleVersion' {{archive}}/Info.plist)"
    cat > build/ExportOptions.plist <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
        <key>method</key><string>app-store-connect</string>
        <key>destination</key><string>{{destination}}</string>
        <key>teamID</key><string>${team}</string>
        <key>signingStyle</key><string>manual</string>
        <key>signingCertificate</key><string>iPhone Distribution</string>
        <key>provisioningProfiles</key><dict>
            <key>org.openmeat.OpenMEAT</key><string>OpenMEAT App Store 2026</string>
            <key>org.openmeat.OpenMEAT.Widgets</key><string>OpenMEAT Widgets App Store 2026</string>
        </dict>
        <key>uploadSymbols</key><true/>
        <key>manageAppVersionAndBuildNumber</key><false/>
    </dict></plist>
    PLIST
    rm -rf {{ipa_dir}}
    xcodebuild -quiet -exportArchive -archivePath {{archive}} -exportPath {{ipa_dir}} \
        -exportOptionsPlist build/ExportOptions.plist -allowProvisioningUpdates "${auth[@]}"
    if [[ "{{destination}}" == "upload" ]]; then
        echo "Uploaded build ${build}. Once App Store Connect processes it (5–15 min): just app-store-submit ${build}"
    else
        echo "Exported build ${build} to {{ipa_dir}}."
    fi

# Show the App Store Connect app, its versions, and recent builds.
app-store-status:
    python3 scripts/app_store.py status

# Push docs/AppStoreListing.md, the age rating, price (free) and availability to App Store Connect.
app-store-metadata:
    python3 scripts/app_store.py metadata

# Upload docs/screenshots/*.png as the App Store screenshots (6.9" iPhone).
app-store-screenshots:
    python3 scripts/app_store.py screenshots

# Attach an uploaded build to the version in project.yml and submit it for App Review.
app-store-submit build:
    python3 scripts/app_store.py submit {{build}}

# Push relay (Cloudflare Worker, optional): tests + typecheck. See relay/README.md.
relay-test:
    cd relay && npm ci --silent && npm run typecheck && npm test

# Deploy the push relay (needs `npx wrangler login` once, and the APNs secrets set).
relay-deploy:
    cd relay && npm ci --silent && npx wrangler deploy
