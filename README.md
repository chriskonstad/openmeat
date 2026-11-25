# OpenMEAT

An open-source iOS app for **cooking** with ThermoWorks RFX probes. Set a target in two taps, watch
every probe and the pit on a live, interactive graph, get an honest estimate of when it'll be done,
jot notes as you go, and look back at every cook afterwards. It uses your ThermoWorks Cloud account;
probe setup and configuration stay in the official ThermoWorks app.

> Unofficial — not affiliated with or endorsed by ThermoWorks.

<p align="center">
  <img src="docs/screenshots/live-cook.png" width="230" alt="Live cook: probe cards with core temp, target, ETA, and the live graph">
  <img src="docs/screenshots/sensors.png" width="230" alt="All four sensors of an RFX MEAT probe, with the coldest highlighted">
  <img src="docs/screenshots/new-cook.png" width="230" alt="New cook: gateway status and each probe with battery, connection and core temp">
</p>
<p align="center">
  <img src="docs/screenshots/notes.png" width="230" alt="Graph with note markers; tapping one shows the note">
  <img src="docs/screenshots/login.png" width="230" alt="Connect with a ThermoWorks Integrations API key, marked as an unofficial companion app">
  <img src="docs/screenshots/history.png" width="230" alt="A finished cook in History with its full graph and notes">
</p>

## Features

- **Built around real RFX hardware.** The gateway (status, Wi-Fi, battery, wired Pro-Series sensors) and each RFX MEAT probe as one probe — its core temperature is the coldest of its four sensors, with an optional "show all sensors" view, before or during a cook.
- **Live, interactive graph.** Every probe and the pit, follow-live, pinch to zoom, drag to pan, touch-and-hold to read exact values, clock or elapsed time, a dot at each line's latest reading, and labeled note markers.
- **Time to target.** A Newton-cooling estimate with an EWMA-smoothed rate constant, stall detection, and a count-up "since target" once it's done.
- **Alerts and Live Activity.** "Almost done" (default 5 minutes before, adjustable) and "target reached" notifications; a Live Activity / Dynamic Island with temperature, elapsed time, ETA countdown and when it last updated.
- **Batteries and connection** for the gateway and every probe before you start, with warnings when one is nearly empty.
- **Notes** with one-tap quick notes ("Wrapped", "Spritzed", …), shown on the graph.
- **History** of every cook with its graph, notes and CSV export.
- **Demo mode** with simulated probes — try it without an account.

See **[docs/SPEC.md](docs/SPEC.md)** for the product and technical spec, including what's known about
the ThermoWorks Cloud data and the limits of background updates on iOS.

## Getting started

Requirements: Xcode 26+, iOS 18+ deployment target, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
make generate          # project.yml → OpenMEAT.xcodeproj
open OpenMEAT.xcodeproj
```

- **OpenMEAT** scheme: the real app (connect with a read-only ThermoWorks Integrations API key from cloud.thermoworks.com → Account → Integrations, or tap *Try demo mode*).
- **OpenMEAT Demo** scheme: launches straight into a running simulated cook at 60× speed: a gateway with a wired ambient sensor plus two probes (a brisket that stalls, and ribs with a low battery).

To run on a device, create `Config/Signing.local.xcconfig` (git-ignored) with your team, and a bundle-ID prefix you own if `org.openmeat` is taken for you:

```
DEVELOPMENT_TEAM = ABCDE12345
OM_BUNDLE_ID_PREFIX = com.yourname
```

Then `just device` builds and installs on a paired iPhone (`just device <udid>` to pick one).
Run `just` with no arguments to list everything.

To release, `just release` archives, signs, and uploads a build to App Store Connect. Then
`just app-store-metadata`, `just app-store-screenshots`, and `just app-store-submit <build>` push
the listing in [docs/AppStoreListing.md](docs/AppStoreListing.md) and submit it for review. They
read an App Store Connect API key from `Config/AppStoreConnect.env` (git-ignored: `ASC_KEY_ID`,
`ASC_ISSUER_ID`, `ASC_KEY_PATH`). The `.p8` key stays in `~/.appstoreconnect/private_keys/` and is
never committed.

## Layout

| Path | What |
| --- | --- |
| `Packages/OpenMEATKit` | All non-UI code, testable on macOS: `ThermoWorksCloud` (API client), `CookCore` (domain, estimator, persistence), `CookSession` (live polling engine), `ThermoWorksMock` (simulator, mock service, HTTP stubs + fixtures) |
| `OpenMEAT/` | SwiftUI app: auth, live cook, interactive chart, notes, history, settings, notifications, Live Activity controller |
| `OpenMEATWidgets/` | Live Activity / Dynamic Island UI |
| `Shared/` | Code compiled into several targets (activity attributes, accessibility IDs) |
| `OpenMEATTests/`, `OpenMEATUITests/` | App unit tests (Swift Testing) and UI tests (XCUITest, demo mode) |

## Tests

```bash
just test-package      # package unit + hermetic integration tests (macOS, seconds)
just test-app          # app unit + UI tests on the simulator
just test              # everything
just test-live         # optional read-only smoke test against the real cloud
                       #   THERMOWORKS_API_KEY=twk_… just test-live
```

Override the simulator with `make test-app SIM="iPhone 17" OS=26.4`.

Demo/test launch arguments: `-OM_MOCK 1 -OM_SCENARIO gatewayAmbient|brisketStall|chickenFast|twoProbesSteak|probeDisconnects|noAmbient -OM_TIME_SCALE 600 -OM_POLL 0.5 -OM_RESET 1 -OM_AUTOSTART 1`.

## License

MIT — see [LICENSE](LICENSE).
