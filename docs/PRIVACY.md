# OpenMEAT Privacy Policy

Effective: November 2026. This policy lives with the open-source code at
https://github.com/chriskonstad/openmeat so any change is publicly visible.

## Short version

OpenMEAT collects nothing about you, tracks nothing, shows no ads, and works without
creating any account. Your ThermoWorks Integrations API key and your cooks stay on your
device. The app talks to ThermoWorks Cloud only to fetch your probe readings.

## What stays on your device

- Your ThermoWorks Integrations API key, stored in the iOS Keychain (this-device-only).
- Your cooks: samples, targets, notes, and settings, stored in the app container.
- Debug diagnostics (device events, never auth endpoints) in the app cache, only in debug builds.

None of this is uploaded anywhere by OpenMEAT — there is no OpenMEAT server.

## What leaves your device

- Requests to ThermoWorks Cloud (`api.cloud.thermoworks.com`) carrying your API key, to fetch
  your devices and channel readings. This is governed by ThermoWorks' own privacy policy.
- Apple push/Live Activity infrastructure if you enable Live Activities or notifications
  (standard iOS behavior).

## What we don't do

No analytics, no tracking, no advertising identifiers, no account creation, no in-app purchases,
no data sale, no third-party SDKs that collect data.

## Contact

Questions: https://github.com/chriskonstad/openmeat
