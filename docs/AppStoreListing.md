# OpenMEAT — App Store listing (v1.0, first release)

Fill the bracketed placeholders in App Store Connect, then upload with `just release`.
`just release` needs `APP_STORE_CONNECT_API_KEY_ID` / `APP_STORE_CONNECT_ISSUER_ID` plus the
`.p8` in `~/.appstoreconnect/private_keys/` — none of which are committed.

## App Information

| Field | Value |
| --- | --- |
| Name | OpenMEAT (verify availability in App Store Connect) |
| Subtitle | RFX cook companion with ETA |
| Bundle ID | `org.openmeat.OpenMEAT` |
| SKU | `openmeat-ios-001` (any unique string; never shown to users) |
| Primary category | Food & Drink |
| Secondary category | Utilities |
| Content rights | Contains no third-party content requiring documented rights |
| Age rating | 4+ (all rating questions answered “No” — see below) |
| Copyright | 2026 OpenMEAT contributors |

## Version 1.0 — What's New

Initial release: live RFX graphs with time-to-target estimates, notes, cook history, Live Activities, and almost-done alerts.

## Promotional text (170 chars, editable anytime without a new version)

Live graphs, honest done-time estimates, and notes for your ThermoWorks RFX cooks. Unofficial, open-source companion.

## Description

OpenMEAT is an open-source companion for cooking with ThermoWorks RFX probes. Set a target in two taps, watch every probe and the pit on a live interactive graph, and get an honest estimate of when dinner will be done.

- Live, interactive graph: every probe and the pit, pinch to zoom, drag to pan, touch-and-hold for exact readings.
- Time to target: a physics-based estimate with stall detection, plus a count-up “since target” once it’s done.
- “Almost done” alerts (default 5 minutes before, adjustable) and “target reached” notifications.
- Live Activity and Dynamic Island with temperature, elapsed time, ETA countdown, and last update.
- Notes with one-tap quick notes (“Wrapped”, “Spritzed”), shown as markers on the graph.
- History of every cook with its graph, notes, and CSV export.
- Batteries and connection for the gateway and every probe, before and during the cook.
- Demo mode with simulated probes — try everything with no account.

Connect with a read-only ThermoWorks Integrations API key (free; created in ThermoWorks Cloud → Account → Integrations). Pairing and probe setup stay in the official ThermoWorks app.

**Not the official ThermoWorks app.** Unofficial and not affiliated with or endorsed by ThermoWorks. Pairing and probe setup stay in the official ThermoWorks app. OpenMEAT is MIT-licensed; source at https://github.com/chriskonstad/openmeat.

## Keywords (67/100 characters)

bbq,smoker,thermometer,probe,grill,brisket,rfx,pit,meat,temperature

## URLs

| Field | Value |
| --- | --- |
| Support URL | https://github.com/chriskonstad/openmeat |
| Marketing URL | https://github.com/chriskonstad/openmeat |
| Privacy Policy URL | https://github.com/chriskonstad/openmeat/blob/main/docs/PRIVACY.md (see `docs/PRIVACY.md`) |

## Screenshots (still needed at full size)

The six concepts in `docs/screenshots/` (live cook, sensors, new cook, note detail,
Dynamic Island, history) are only 460×1000 — recapture them from the simulator at required sizes:

| Slot | Size |
| --- | --- |
| iPhone 6.9" display | 1290×2796 or 1320×2868 |
| iPhone 6.5" display | 1242×2688 or 1284×2778 |
| iPad 13" display (optional, app runs on iPad) | 2048×2732 or 2064×2752 |

Captured at 1320×2868 via `just screenshots` from `OpenMEATUITests/ScreenshotTests.swift`
(login, new cook, live cook, all sensors, notes, history — all in `docs/screenshots/`).
The Dynamic Island shot needs a real-device capture during a live cook; upload the six
simulator shots first and add it later. App preview video: none for v1.

## Age rating questionnaire (all “No” → 4+)

No cartoon/fantasy violence, realistic violence, sexual content, nudity, language, horror, gambling,
alcohol/tobacco/drugs, contests, messaging with strangers, user-generated content, data collection
beyond the privacy policy, or health claims. No account creation; no ads; no in-app purchases.

## Export compliance

`ITSAppUsesNonExemptEncryption = false` is already in `OpenMEAT/Info.plist` (HTTPS only) —
no annual self-classification report needed, and no export prompt on upload.

## App Review notes (paste into the review notes field)

> No login needed to review: tap “Try demo mode (simulated probes)” on the launch screen for a
> full simulated cook. Connecting real hardware needs a free read-only ThermoWorks Integrations
> API key (ThermoWorks Cloud → Account → Integrations); probe pairing and configuration are
> done in the official ThermoWorks app and are intentionally out of scope.
> Contact: https://github.com/chriskonstad/openmeat

## Release plan

1. Create the app record in App Store Connect (name “OpenMEAT”, bundle ID above).
2. `just release` uploads this build to TestFlight.
3. Internal testing → external TestFlight group → phased release (or manual release) for 1.0.
