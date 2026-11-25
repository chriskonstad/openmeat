# OpenMEAT: App Store listing

This file is the source of truth for the App Store listing. `scripts/app_store.py metadata`
pushes every fenced block below to App Store Connect, so edit here, not in the web UI.
The script finds each value by its `###` heading, so keep those headings as they are.

Release flow (see `just --list`):

1. `just release` archives, signs, and uploads a build. The build number is a timestamp.
2. `just app-store-metadata` pushes this listing, the age rating, price (free) and availability.
3. `just app-store-screenshots` uploads `docs/screenshots/` (6.9" iPhone, 1320×2868).
4. `just app-store-submit <build>` attaches the build and submits it for review. The version
   goes live automatically once Apple approves it.

Credentials come from `Config/AppStoreConnect.env` (git-ignored: `ASC_KEY_ID`, `ASC_ISSUER_ID`,
`ASC_KEY_PATH`) or the same names in the environment. The `.p8` key stays in
`~/.appstoreconnect/private_keys/` and is never committed.

## One-time setup in the App Store Connect website

The App Store Connect API can't do these steps, so they're done once in the website:

- **Create the app** (Apps → + → New App): platform iOS, name `OpenMEAT`, primary language
  English (U.S.), bundle ID `org.openmeat.OpenMEAT`, SKU `openmeat-ios-001`, full access.
- **App Privacy** → Get Started → "No, we do not collect data from this app" → Publish.
- **App Review Information**: contact name, phone, and email (the script fills in the notes).

## App information

### Name

```
OpenMEAT
```

### Subtitle

```
Live BBQ graphs & done times
```

### Primary category

```
FOOD_AND_DRINK
```

### Secondary category

```
UTILITIES
```

### Privacy policy URL

```
https://github.com/chriskonstad/openmeat/blob/main/docs/PRIVACY.md
```

### Copyright

```
2026 OpenMEAT contributors
```

Content rights: the app shows the user's own probe readings from ThermoWorks Cloud, fetched
with the user's own read-only key through ThermoWorks' official, public Integrations API.
The script declares that it accesses third-party content and that it has the rights to.

Age rating: 4+. The script answers every age-rating question "None" or "No": there's no
violence, mature content, gambling, web browsing, messaging, user-generated content, ads,
or health or medical content.

Price: free, in every territory. No in-app purchases.

## Version 1.0

### Promotional text

```
Know when it'll be done. Live graphs, a stall-aware done-time estimate, alerts and notes for your ThermoWorks RFX probes. Free and open source, with no ads.
```

### Keywords

```
smoker,thermometer,probe,grill,brisket,pit,temperature,barbecue,meat,cooking,timer,alarm,ribs,stall
```

### Description

```
OpenMEAT turns your ThermoWorks RFX probes into a cook dashboard: a live graph of every probe and the pit, an honest estimate of when it'll be done, alerts before it's ready, and notes you can look back on.

REQUIRES THERMOWORKS RFX
OpenMEAT reads your probes from ThermoWorks Cloud with a free, read-only Integrations API key that you create in ThermoWorks Cloud (Account → Integrations). It doesn't pair or set up probes; keep using the official ThermoWorks app for that. No hardware yet? Tap "Try demo mode" to explore with simulated probes.

KNOW WHEN IT'LL BE DONE
• Set a target in two taps, with a wheel or presets for beef, pork, poultry and fish.
• A time-to-target estimate based on how meat actually heats, which learns from your cook and recognizes the stall.
• Once it reaches temperature, a "since target" timer counts up so you know how long it's been.

A GRAPH YOU CAN READ
• Every probe and the pit on one live chart.
• Pinch to zoom, drag to pan, and touch and hold for exact readings.
• Clock or elapsed time, target lines, and your notes as markers.

ON YOUR LOCK SCREEN
• A Live Activity and Dynamic Island with temperature, elapsed time, an ETA countdown, and when it last updated.
• An "almost done" alert (5 minutes ahead by default, adjustable) and a "target reached" alert.

BUILT FOR RFX
• Each RFX MEAT probe shows its core temperature, the coldest of its four sensors, with all four one tap away.
• Gateway and probe batteries and connection, with a warning before you start a long cook on a low battery.
• Wired Pro-Series sensors on the gateway work as pit probes.

NOTES AND HISTORY
• One-tap quick notes like "Wrapped", "Spritzed" and "Added wood", or write your own.
• Every cook is saved with its graph and notes. Export any cook as CSV.

PRIVATE AND OPEN SOURCE
No account to create, no ads, no tracking, no analytics. Your API key stays in the iOS Keychain and your cooks stay on your iPhone. OpenMEAT is free and MIT-licensed: github.com/chriskonstad/openmeat

OpenMEAT is an unofficial app. It is not made by, affiliated with, or endorsed by ThermoWorks. ThermoWorks and RFX are trademarks of their owner.
```

### Support URL

```
https://github.com/chriskonstad/openmeat/issues
```

### Marketing URL

```
https://github.com/chriskonstad/openmeat
```

### Review notes

```
No sign-in is needed to review. On the first screen, tap "Try demo mode (simulated probes)". It runs a full simulated cook at 30x speed: an RFX gateway with a wired pit sensor and two wireless probes, one with a low battery.

To see everything: tap Start, tap a probe's "Set target" chip and then Set to see the done-time estimate, tap a quick note such as "Wrapped", then tap End to save the cook to History. Live Activities and alerts work in demo mode too.

With real hardware, OpenMEAT reads the user's own probe data through ThermoWorks' official, public, read-only Integrations API (https://cloud.thermoworks.com/api/docs/), using an API key that each user creates in their own ThermoWorks Cloud account. Probe pairing and setup happen in the official ThermoWorks app and are intentionally out of scope. The app is clearly labeled as unofficial on its first screen and in its description.

OpenMEAT has no server, no account system, no ads, no analytics, and no in-app purchases. Source code: https://github.com/chriskonstad/openmeat
```

## Screenshots

`just screenshots` captures these into `docs/screenshots/` in demo mode on an iPhone 17 Pro Max
simulator (1320×2868, the 6.9" size, which App Store Connect scales down for smaller iPhones).
`just app-store-screenshots` uploads them in this order:

1. `live-cook.png`: a cook with a target and ETA counting down
2. `notes.png`: notes as markers on the graph
3. `sensors.png`: all four sensors of an RFX MEAT probe
4. `new-cook.png`: gateway and probe batteries and connection before a cook
5. `history.png`: a finished cook in History
6. `login.png`: connecting with an Integrations API key, labeled unofficial

No iPad screenshots are needed: the app is iPhone-only. No app preview video for 1.0.

## Export compliance

`ITSAppUsesNonExemptEncryption = false` is set in `project.yml` (HTTPS only), so uploads skip
the export-compliance questions.
