// Pure relay logic: no Cloudflare or network APIs, so it unit-tests in plain Node.

/** Seconds between 1970-01-01 and 2001-01-01. Swift's default `JSONEncoder` writes `Date` as
 * seconds since 2001 (reference date), and ActivityKit decodes push content-state the same way. */
export const REFERENCE_EPOCH_OFFSET = 978_307_200;

export const toReferenceSeconds = (unixMs: number): number => unixMs / 1000 - REFERENCE_EPOCH_OFFSET;
export const fromReferenceSeconds = (ref: number): number => (ref + REFERENCE_EPOCH_OFFSET) * 1000;

/** Mirror of the app's `CookActivityAttributes.ContentState` (dates as reference-epoch seconds).
 * Unknown keys the app adds later pass through untouched. */
export interface ContentState {
  probeLabel: string;
  currentCelsius?: number | null;
  targetCelsius?: number | null;
  startCelsius?: number | null;
  eta?: number | null;
  targetReachedAt?: number | null;
  status?: string | null;
  unit: string;
  updatedAt: number;
  isDataStale?: boolean;
  isEnded?: boolean;
  [key: string]: unknown;
}

export interface ChannelRef {
  deviceSerial: string;
  /** Channel number as the app keys it (`number` when present, else the channel `id`). */
  number: string;
}

export type ApnsEnvironment = "development" | "production";

/** Everything the relay keeps for one Live Activity. */
export interface Registration {
  id: string;
  /** SHA-256 (hex) of the bearer secret handed back to the app. */
  secretHash: string;
  pushToken: string;
  apnsEnvironment: ApnsEnvironment;
  /** ThermoWorks Integrations API key (read-only). Deleted with the registration. */
  thermoworksApiKey: string;
  channel: ChannelRef;
  /** Bundle ID of the app; the APNs topic is `<bundleID>.push-type.liveactivity`. */
  bundleID: string;
  state: ContentState;
  pollSeconds: number;
  /** Unix ms. */
  createdAt: number;
  expiresAt: number;
  lastPushAt: number;
  lastReadingAt: number | null;
  /** ThermoWorks `ETag` for conditional polling. */
  etag: string | null;
  /** Unix ms before which we must not poll (429 Retry-After). */
  backoffUntil: number;
  consecutiveErrors: number;
}

export interface Reading {
  celsius: number | null;
  /** Unix ms of the reading (`lastTelemetrySaved` ?? `lastSeen`), null if unknown. */
  readingAt: number | null;
}

interface ApiChannel {
  id: string;
  number?: number | string | null;
  value?: number | null;
  units?: string | null;
  lastTelemetrySaved?: string | null;
  lastSeen?: string | null;
}

interface ApiDevice {
  id: string;
  serial?: string | null;
  lastSeen?: string | null;
  channels?: ApiChannel[];
}

export function toCelsius(value: number, units: string | null | undefined): number | null {
  switch ((units ?? "").toUpperCase()) {
    case "C":
      return value;
    case "F":
      return ((value - 32) * 5) / 9;
    default:
      return null; // non-temperature channel (humidity, etc.)
  }
}

function parseTime(value: string | null | undefined): number | null {
  if (!value) return null;
  const ms = Date.parse(value);
  return Number.isNaN(ms) ? null : ms;
}

/** Finds `ref` in a `GET /v1/devices` body, matching the app's serial/number fallbacks. */
export function findReading(body: unknown, ref: ChannelRef): Reading | null {
  const devices = (body as { devices?: ApiDevice[] } | null)?.devices;
  if (!Array.isArray(devices)) return null;
  const device = devices.find((d) => (d.serial ? d.serial : d.id) === ref.deviceSerial);
  if (!device) return null;
  const channel = (device.channels ?? []).find(
    (c) => String(c.number ?? c.id) === ref.number,
  );
  if (!channel) return null;
  const celsius =
    typeof channel.value === "number" ? toCelsius(channel.value, channel.units) : null;
  return {
    celsius,
    readingAt: parseTime(channel.lastTelemetrySaved) ?? parseTime(channel.lastSeen) ?? parseTime(device.lastSeen),
  };
}

export interface TickOutcome {
  state: ContentState;
  /** Whether to send a push now. */
  push: boolean;
  /** One-time alert, e.g. when the probe first reaches its target. */
  alert: { title: string; body: string } | null;
  /** Higher APNs priority for meaningful changes (target reached). */
  urgent: boolean;
}

export const STALE_DATA_AFTER_MS = 5 * 60_000;
/** Re-push unchanged state this often so the activity's `stale-date` keeps moving forward. */
export const HEARTBEAT_MS = 2 * 60_000;

const round1 = (n: number) => Math.round(n * 10) / 10;

function formatTemp(celsius: number, unit: string): string {
  const value = unit.toUpperCase() === "C" ? celsius : (celsius * 9) / 5 + 32;
  return `${Math.round(value)}°${unit.toUpperCase() === "C" ? "C" : "F"}`;
}

/** Folds a fresh reading into the activity state and decides whether to push. */
export function applyReading(
  reg: Pick<Registration, "state" | "lastPushAt" | "lastReadingAt">,
  reading: Reading | null,
  now: number,
): TickOutcome {
  const prev = reg.state;
  const next: ContentState = { ...prev };
  let alert: TickOutcome["alert"] = null;
  let urgent = false;

  const readingAt = reading?.readingAt ?? reg.lastReadingAt;
  if (reading && reading.celsius !== null) {
    next.currentCelsius = round1(reading.celsius);
    if (readingAt !== null) {
      // Never move `updatedAt` backwards (the app may have pushed something newer).
      next.updatedAt = Math.max(prev.updatedAt, toReferenceSeconds(readingAt));
    }
  }
  next.isDataStale = readingAt === null ? true : now - readingAt > STALE_DATA_AFTER_MS;

  const target = next.targetCelsius;
  if (
    typeof target === "number" &&
    typeof next.currentCelsius === "number" &&
    next.currentCelsius >= target &&
    (next.targetReachedAt === null || next.targetReachedAt === undefined)
  ) {
    next.targetReachedAt = toReferenceSeconds(readingAt ?? now);
    next.eta = null;
    next.status = null;
    alert = {
      title: `${next.probeLabel} is done`,
      body: `Reached ${formatTemp(target, next.unit)} target.`,
    };
    urgent = true;
  }

  const changed =
    next.currentCelsius !== prev.currentCelsius ||
    next.isDataStale !== prev.isDataStale ||
    next.targetReachedAt !== prev.targetReachedAt;
  const push = changed || now - reg.lastPushAt >= HEARTBEAT_MS;
  return { state: next, push, alert, urgent };
}

/** ActivityKit push body. https://developer.apple.com/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications */
export function buildPayload(
  state: ContentState,
  now: number,
  opts: { event?: "update" | "end"; staleAfterMs?: number; alert?: TickOutcome["alert"]; dismissAt?: number } = {},
): Record<string, unknown> {
  const aps: Record<string, unknown> = {
    timestamp: Math.floor(now / 1000),
    event: opts.event ?? "update",
    "content-state": state,
    "stale-date": Math.floor((now + (opts.staleAfterMs ?? 3 * 60_000)) / 1000),
  };
  if (opts.alert) {
    aps.alert = { title: opts.alert.title, body: opts.alert.body, sound: "default" };
  }
  if (opts.event === "end" && opts.dismissAt) {
    aps["dismissal-date"] = Math.floor(opts.dismissAt / 1000);
  }
  return { aps };
}

/** Bounds on the poll cadence. ThermoWorks caches `/v1/devices` for 15s; free keys allow 4/min. */
export const clampPollSeconds = (s: unknown): number =>
  typeof s === "number" && Number.isFinite(s) ? Math.min(300, Math.max(20, Math.round(s))) : 30;

/** Exponential backoff for transient failures, capped at 5 minutes. */
export const backoffMs = (consecutiveErrors: number, pollSeconds: number): number =>
  Math.min(5 * 60_000, pollSeconds * 1000 * 2 ** Math.min(consecutiveErrors, 4));

export interface ValidationError {
  error: string;
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const isHex = (s: unknown, min: number, max: number): s is string =>
  typeof s === "string" && s.length >= min && s.length <= max && /^[0-9a-fA-F]+$/.test(s);

export interface RegistrationInput {
  pushToken: string;
  apnsEnvironment: ApnsEnvironment;
  thermoworksApiKey: string;
  channel: ChannelRef;
  bundleID: string;
  state: ContentState;
  pollSeconds: number;
}

/** Validates a `POST /v1/activities` body. Keeps the stored state small (< 4 KB APNs limit). */
export function parseRegistration(body: unknown, allowedBundleIDs: string[]): RegistrationInput | ValidationError {
  if (!isObject(body)) return { error: "body must be a JSON object" };
  const { pushToken, apnsEnvironment, thermoworksApiKey, channel, bundleID, state, pollSeconds } = body;
  if (!isHex(pushToken, 32, 512)) return { error: "pushToken must be hex" };
  if (apnsEnvironment !== "development" && apnsEnvironment !== "production") {
    return { error: "apnsEnvironment must be development or production" };
  }
  if (typeof thermoworksApiKey !== "string" || thermoworksApiKey.length < 8 || thermoworksApiKey.length > 512) {
    return { error: "thermoworksApiKey is required" };
  }
  if (!isObject(channel) || typeof channel.deviceSerial !== "string" || typeof channel.number !== "string") {
    return { error: "channel.deviceSerial and channel.number are required" };
  }
  if (typeof bundleID !== "string" || !allowedBundleIDs.includes(bundleID)) {
    return { error: "bundleID not allowed" };
  }
  const stateError = validateState(state);
  if (stateError) return stateError;
  return {
    pushToken: pushToken.toLowerCase(),
    apnsEnvironment,
    thermoworksApiKey,
    channel: { deviceSerial: channel.deviceSerial, number: channel.number },
    bundleID,
    state: state as ContentState,
    pollSeconds: clampPollSeconds(pollSeconds),
  };
}

export function validateState(state: unknown): ValidationError | null {
  if (!isObject(state) || typeof state.probeLabel !== "string" || typeof state.unit !== "string" || typeof state.updatedAt !== "number") {
    return { error: "state must be a CookActivityAttributes.ContentState" };
  }
  if (JSON.stringify(state).length > 2048) return { error: "state too large" };
  return null;
}

/** `PATCH`-style update from the app: new token, fresher state (ETA), cadence. */
export function parseUpdate(body: unknown): Partial<Pick<Registration, "pushToken" | "state" | "pollSeconds">> | ValidationError {
  if (!isObject(body)) return { error: "body must be a JSON object" };
  const out: Partial<Pick<Registration, "pushToken" | "state" | "pollSeconds">> = {};
  if (body.pushToken !== undefined) {
    if (!isHex(body.pushToken, 32, 512)) return { error: "pushToken must be hex" };
    out.pushToken = body.pushToken.toLowerCase();
  }
  if (body.state !== undefined) {
    const err = validateState(body.state);
    if (err) return err;
    out.state = body.state as ContentState;
  }
  if (body.pollSeconds !== undefined) out.pollSeconds = clampPollSeconds(body.pollSeconds);
  return out;
}
