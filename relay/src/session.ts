// One relayed Live Activity. Platform-neutral: the Durable Object supplies storage, alarms and fetch.

import { sendLiveActivityPush, type ApnsCredentials } from "./apns";
import {
  applyReading,
  backoffMs,
  buildPayload,
  findReading,
  parseRegistration,
  parseUpdate,
  type Registration,
} from "./core";

export interface SessionStorage {
  get(): Promise<Registration | null>;
  put(reg: Registration): Promise<void>;
  /** Deletes the registration and any pending alarm. */
  clear(): Promise<void>;
  setAlarm(at: number): Promise<void>;
}

export interface SessionDeps {
  storage: SessionStorage;
  fetch: typeof fetch;
  now: () => number;
  apns: ApnsCredentials;
  thermoworksBaseURL: string;
  allowedBundleIDs: string[];
  log?: (msg: string) => void;
}

/** Live Activities last 8h plus up to 4h on the Lock Screen afterwards; stop relaying after that. */
export const MAX_LIFETIME_MS = 12 * 3600_000;

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

export async function sha256Hex(s: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Constant-time comparison of equal-length hex strings. */
function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export class RelaySession {
  constructor(private deps: SessionDeps) {}

  private log(msg: string) {
    this.deps.log?.(msg);
  }

  /** `POST /v1/activities` (already routed to a fresh object). Validates the ThermoWorks key with
   * a first poll and pushes once, so a bad key or token fails fast. */
  async register(id: string, secret: string, body: unknown): Promise<Response> {
    const input = parseRegistration(body, this.deps.allowedBundleIDs);
    if ("error" in input) return json(400, input);
    const now = this.deps.now();
    const reg: Registration = {
      id,
      secretHash: await sha256Hex(secret),
      ...input,
      createdAt: now,
      expiresAt: now + MAX_LIFETIME_MS,
      lastPushAt: 0,
      lastReadingAt: null,
      etag: null,
      backoffUntil: 0,
      consecutiveErrors: 0,
    };
    const poll = await this.poll(reg);
    if (poll.kind === "unauthorized") return json(400, { error: "ThermoWorks rejected the API key" });
    if (poll.kind === "ok" && poll.body !== null && findReading(poll.body, reg.channel) === null) {
      return json(400, { error: "channel not found on this API key" });
    }
    await this.deps.storage.put(reg);
    await this.tick();
    const stored = await this.deps.storage.get();
    if (!stored) return json(410, { error: "push token rejected by APNs" });
    return json(201, { id, secret, pollSeconds: reg.pollSeconds, expiresAt: new Date(reg.expiresAt).toISOString() });
  }

  async authorize(request: Request): Promise<Registration | Response> {
    const reg = await this.deps.storage.get();
    if (!reg) return json(404, { error: "not found" });
    const header = request.headers.get("authorization") ?? "";
    const secret = header.startsWith("Bearer ") ? header.slice(7) : "";
    if (!secret || !safeEqual(await sha256Hex(secret), reg.secretHash)) return json(401, { error: "unauthorized" });
    return reg;
  }

  /** `PUT /v1/activities/:id`: new push token, fresher state (ETA from the app), or cadence. */
  async update(request: Request): Promise<Response> {
    const reg = await this.authorize(request);
    if (reg instanceof Response) return reg;
    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return json(400, { error: "invalid JSON" });
    }
    const patch = parseUpdate(body);
    if ("error" in patch) return json(400, patch);
    const next: Registration = { ...reg, ...patch };
    if (patch.state) {
      // The app knows best right now (it has the estimator); keep it and don't double-alert.
      next.lastPushAt = this.deps.now();
    }
    await this.deps.storage.put(next);
    await this.deps.storage.setAlarm(Math.max(this.deps.now() + 1000, next.backoffUntil));
    return json(200, { ok: true, pollSeconds: next.pollSeconds });
  }

  /** `DELETE /v1/activities/:id`: the cook ended or the user turned the relay off. */
  async remove(request: Request): Promise<Response> {
    const reg = await this.authorize(request);
    if (reg instanceof Response) return reg;
    await this.deps.storage.clear();
    this.log(`relay ${reg.id} removed by app`);
    return new Response(null, { status: 204 });
  }

  private async poll(
    reg: Registration,
  ): Promise<{ kind: "ok"; body: unknown | null; etag: string | null } | { kind: "unauthorized" } | { kind: "rateLimited"; retryAfterMs: number } | { kind: "error"; detail: string }> {
    let res: Response;
    try {
      res = await this.deps.fetch(`${this.deps.thermoworksBaseURL}/v1/devices`, {
        headers: {
          accept: "application/json",
          authorization: `Bearer ${reg.thermoworksApiKey}`,
          ...(reg.etag ? { "if-none-match": reg.etag } : {}),
        },
      });
    } catch (err) {
      return { kind: "error", detail: String(err) };
    }
    if (res.status === 304) return { kind: "ok", body: null, etag: reg.etag };
    if (res.status === 200) {
      try {
        return { kind: "ok", body: await res.json(), etag: res.headers.get("etag") };
      } catch (err) {
        return { kind: "error", detail: `decode: ${err}` };
      }
    }
    if (res.status === 401 || res.status === 403) return { kind: "unauthorized" };
    if (res.status === 429) {
      const retry = Number(res.headers.get("retry-after"));
      return { kind: "rateLimited", retryAfterMs: Number.isFinite(retry) && retry > 0 ? retry * 1000 : 60_000 };
    }
    return { kind: "error", detail: `HTTP ${res.status}` };
  }

  /** Alarm handler: poll, patch, push, schedule the next run (or stop). */
  async tick(): Promise<void> {
    const reg = await this.deps.storage.get();
    if (!reg) return;
    const now = this.deps.now();

    if (now >= reg.expiresAt || reg.state.isEnded) {
      await this.endActivity(reg, now);
      return;
    }
    if (now < reg.backoffUntil) {
      await this.deps.storage.setAlarm(reg.backoffUntil);
      return;
    }

    const poll = await this.poll(reg);
    if (poll.kind === "unauthorized") {
      this.log(`relay ${reg.id}: ThermoWorks key rejected; stopping`);
      await this.deps.storage.clear();
      return;
    }
    if (poll.kind === "rateLimited" || poll.kind === "error") {
      const consecutiveErrors = reg.consecutiveErrors + 1;
      const wait = poll.kind === "rateLimited" ? poll.retryAfterMs : backoffMs(consecutiveErrors, reg.pollSeconds);
      this.log(`relay ${reg.id}: poll ${poll.kind}${poll.kind === "error" ? ` ${poll.detail}` : ""}; retry in ${wait / 1000}s`);
      const next = { ...reg, consecutiveErrors, backoffUntil: now + wait };
      // Keep the Lock Screen honest while ThermoWorks is unreachable.
      const outcome = applyReading(next, null, now);
      await this.maybePush(next, outcome, now);
      return;
    }

    const reading = poll.body === null ? null : findReading(poll.body, reg.channel);
    const outcome = applyReading(reg, reading, now);
    const next: Registration = {
      ...reg,
      etag: poll.etag,
      consecutiveErrors: 0,
      backoffUntil: 0,
      lastReadingAt: reading?.readingAt ?? reg.lastReadingAt,
    };
    await this.maybePush(next, outcome, now);
  }

  private async maybePush(reg: Registration, outcome: ReturnType<typeof applyReading>, now: number) {
    let next: Registration = { ...reg, state: outcome.state };
    if (outcome.push) {
      const result = await sendLiveActivityPush({
        fetch: this.deps.fetch,
        creds: this.deps.apns,
        environment: reg.apnsEnvironment,
        bundleID: reg.bundleID,
        pushToken: reg.pushToken,
        payload: buildPayload(outcome.state, now, { alert: outcome.alert }),
        urgent: outcome.urgent,
        now,
      });
      if (!result.ok && result.gone) {
        this.log(`relay ${reg.id}: APNs ${result.status} ${result.reason}; stopping`);
        await this.deps.storage.clear();
        return;
      }
      if (result.ok) {
        next = { ...next, lastPushAt: now };
      } else {
        this.log(`relay ${reg.id}: APNs ${result.status} ${result.reason}`);
      }
    }
    await this.deps.storage.put(next);
    await this.deps.storage.setAlarm(Math.max(now + next.pollSeconds * 1000, next.backoffUntil));
  }

  private async endActivity(reg: Registration, now: number) {
    // Best effort: leave the final state on screen briefly, then stop.
    await sendLiveActivityPush({
      fetch: this.deps.fetch,
      creds: this.deps.apns,
      environment: reg.apnsEnvironment,
      bundleID: reg.bundleID,
      pushToken: reg.pushToken,
      payload: buildPayload({ ...reg.state, isEnded: true }, now, { event: "end", dismissAt: now + 30 * 60_000 }),
      urgent: false,
      now,
    }).catch(() => undefined);
    this.log(`relay ${reg.id}: ended`);
    await this.deps.storage.clear();
  }
}
