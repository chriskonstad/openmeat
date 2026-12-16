# OpenMEAT push relay (optional)

iOS suspends OpenMEAT shortly after you lock your phone, so the Live Activity can only refresh
when the system happens to wake the app — often 5+ minutes apart. This tiny Cloudflare Worker
fixes that: while a cook is running it polls the ThermoWorks Integrations API every ~30 s and
pushes updates straight to the Live Activity through APNs, the same way first-party apps do.

It runs comfortably on Cloudflare's **free** Workers plan. The app works fully without it.

## How it works

```
OpenMEAT ──POST /v1/activities──▶ Worker ──▶ Durable Object (one per Live Activity)
  (push token, API key,                       │ alarm every 30 s (60 s while the app is open)
   probe channel, state)                      ├─▶ GET api.cloud.thermoworks.com/v1/devices
                                              └─▶ POST api.push.apple.com (ActivityKit push)
```

- The Worker patches temperature, "updated" time, stale flag, and target-reached (with a one-time
  "Brisket is done" alert) into the activity's state. The **ETA** comes from the app, which sends
  it whenever it changes noticeably — the estimator lives in the app.
- Each registration is isolated in its own Durable Object and deleted when the cook ends, APNs
  reports the token gone, the ThermoWorks key is rejected, or after 12 hours.
- The app gets a random bearer secret per registration; only its SHA-256 is stored.
- Nothing is logged except random registration ids and error codes.

## Deploy

You need a Cloudflare account (free) and an Apple Developer account.

1. **APNs key** — developer.apple.com → Certificates, IDs & Profiles → Keys → **+** → enable
   *Apple Push Notifications service (APNs)* → download `AuthKey_XXXXXXXXXX.p8` (one-time
   download; keep it somewhere safe, **never** in this repo). Note the Key ID and your Team ID.
2. **App ID** — make sure *Push Notifications* is enabled for `org.openmeat.OpenMEAT` (Xcode's
   automatic signing does this when you build to a device).
3. **Cloudflare**
   ```sh
   cd relay
   npm ci
   npx wrangler login                      # opens the browser
   npx wrangler deploy                     # prints https://openmeat-relay.<you>.workers.dev
   npx wrangler secret put APNS_KEY_P8 < ~/path/to/AuthKey_XXXXXXXXXX.p8
   npx wrangler secret put APNS_KEY_ID     # paste the 10-character Key ID
   npx wrangler secret put APNS_TEAM_ID    # paste your 10-character Team ID
   curl https://openmeat-relay.<you>.workers.dev/health   # {"ok":true}
   ```
   If you use your own bundle ID, change `ALLOWED_BUNDLE_IDS` in `wrangler.jsonc`.
4. **App** — Settings → *Lock Screen push relay* → paste the workers.dev URL. It applies from the
   next cook.

Watch it live with `npx wrangler tail`.

## Develop

```sh
npm test            # unit + session tests (Node, no Cloudflare account needed)
npm run typecheck
npx wrangler dev    # local runtime; put secrets in relay/.dev.vars (git-ignored)
```

Local `wrangler dev` can exercise everything except the final APNs call: APNs is HTTP/2-only
and the local runtime has no HTTP/2 client. Deployed Workers can reach APNs.

## Free-plan budget

Per active cook: ~2 Durable Object alarms/min, ≤2 ThermoWorks requests/min, ≤1 APNs push/min,
and a few KB of storage. That is well inside the free plan's daily Workers/Durable Objects limits
for a handful of simultaneous cooks. A free ThermoWorks key allows 4 requests/min and 3,000/day;
the relay polls every 60 s while the app is open (the app polls too) and every 30 s once it's
suspended.
