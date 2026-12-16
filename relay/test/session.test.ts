import { beforeEach, describe, expect, it } from "vitest";
import { resetTokenCache } from "../src/apns";
import { toReferenceSeconds, type Registration } from "../src/core";
import { MAX_LIFETIME_MS, RelaySession, type SessionStorage } from "../src/session";

const BUNDLE = "org.openmeat.OpenMEAT";
const TOKEN = "ab".repeat(32);
const TW_KEY = "twk_test_not_a_real_key";
const START = Date.parse("2026-12-15T20:00:00Z");

class MemoryStorage implements SessionStorage {
  reg: Registration | null = null;
  alarm: number | null = null;
  async get() {
    return this.reg ? structuredClone(this.reg) : null;
  }
  async put(reg: Registration) {
    this.reg = structuredClone(reg);
  }
  async clear() {
    this.reg = null;
    this.alarm = null;
  }
  async setAlarm(at: number) {
    this.alarm = at;
  }
}

interface Call {
  url: string;
  headers: Record<string, string>;
  body: any;
}

/** Fake ThermoWorks + APNs. */
class FakeNet {
  calls: Call[] = [];
  twStatus = 200;
  twHeaders: Record<string, string> = { etag: '"v1"' };
  fahrenheit = 160;
  readingAt = "2026-12-15T19:59:30Z";
  apnsStatus = 200;
  apnsReason = "";

  fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    const headers = Object.fromEntries(new Headers(init?.headers).entries());
    this.calls.push({ url, headers, body: init?.body ? JSON.parse(String(init.body)) : null });
    if (url.startsWith("https://tw.test/v1/devices")) {
      if (this.twStatus !== 200) return new Response("{}", { status: this.twStatus, headers: this.twHeaders });
      return Response.json(
        {
          devices: [
            {
              id: "gw",
              serial: "RFX-GW",
              channels: [{ id: "0", number: 0, value: this.fahrenheit, units: "F", lastTelemetrySaved: this.readingAt }],
            },
          ],
        },
        { headers: this.twHeaders },
      );
    }
    if (url.includes("push.apple.com/3/device/")) {
      if (this.apnsStatus === 200) return new Response(null, { status: 200, headers: { "apns-id": "x" } });
      return Response.json({ reason: this.apnsReason }, { status: this.apnsStatus });
    }
    return new Response("unexpected", { status: 599 });
  }) as typeof fetch;

  get pushes() {
    return this.calls.filter((c) => c.url.includes("push.apple.com"));
  }
  get polls() {
    return this.calls.filter((c) => c.url.startsWith("https://tw.test"));
  }
}

async function makeKey() {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  const b64 = btoa(String.fromCharCode(...pkcs8)).replace(/(.{64})/g, "$1\n");
  return { pem: `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----\n`, publicKey: pair.publicKey };
}

const registrationBody = (over: Record<string, unknown> = {}) => ({
  pushToken: TOKEN,
  apnsEnvironment: "development",
  thermoworksApiKey: TW_KEY,
  channel: { deviceSerial: "RFX-GW", number: "0" },
  bundleID: BUNDLE,
  pollSeconds: 30,
  state: {
    probeLabel: "Brisket",
    currentCelsius: 60,
    targetCelsius: 95,
    startCelsius: 5,
    eta: toReferenceSeconds(START + 3 * 3600_000),
    unit: "F",
    updatedAt: toReferenceSeconds(START - 300_000),
    isDataStale: false,
    isEnded: false,
  },
  ...over,
});

describe("RelaySession", () => {
  let storage: MemoryStorage;
  let net: FakeNet;
  let now: number;
  let key: Awaited<ReturnType<typeof makeKey>>;
  let session: RelaySession;

  beforeEach(async () => {
    resetTokenCache();
    storage = new MemoryStorage();
    net = new FakeNet();
    now = START;
    key = await makeKey();
    session = new RelaySession({
      storage,
      fetch: net.fetch,
      now: () => now,
      apns: { privateKeyPem: key.pem, keyID: "KEYID12345", teamID: "TEAMID1234" },
      thermoworksBaseURL: "https://tw.test",
      allowedBundleIDs: [BUNDLE],
    });
  });

  it("registers, polls with the key in a header, and pushes a signed ActivityKit update", async () => {
    const res = await session.register("a".repeat(32), "s3cret", registrationBody());
    expect(res.status).toBe(201);
    const body = (await res.json()) as { id: string; secret: string };
    expect(body.secret).toBe("s3cret");

    expect(net.polls[0].headers.authorization).toBe(`Bearer ${TW_KEY}`);
    expect(net.polls[0].url).not.toContain(TW_KEY);

    expect(net.pushes).toHaveLength(1);
    const push = net.pushes[0];
    expect(push.url).toBe(`https://api.sandbox.push.apple.com/3/device/${TOKEN}`);
    expect(push.headers["apns-topic"]).toBe(`${BUNDLE}.push-type.liveactivity`);
    expect(push.headers["apns-push-type"]).toBe("liveactivity");
    expect(push.headers["apns-priority"]).toBe("5");
    expect(push.body.aps.event).toBe("update");
    expect(push.body.aps["content-state"].currentCelsius).toBeCloseTo(71.1, 1);
    expect(push.body.aps["content-state"].eta).toBe(registrationBody().state.eta);

    // The provider token is a valid ES256 JWT for our key.
    const jwt = push.headers.authorization.replace(/^bearer /, "");
    const [h, p, s] = jwt.split(".");
    const dec = (x: string) => Uint8Array.from(atob(x.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
    expect(JSON.parse(new TextDecoder().decode(dec(h)))).toEqual({ alg: "ES256", kid: "KEYID12345" });
    expect(JSON.parse(new TextDecoder().decode(dec(p)))).toEqual({ iss: "TEAMID1234", iat: START / 1000 });
    const valid = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key.publicKey, dec(s), new TextEncoder().encode(`${h}.${p}`));
    expect(valid).toBe(true);

    // Secret is stored hashed, next poll scheduled.
    expect(storage.reg?.secretHash).not.toContain("s3cret");
    expect(storage.alarm).toBe(START + 30_000);
  });

  it("rejects a bad ThermoWorks key without storing anything", async () => {
    net.twStatus = 401;
    const res = await session.register("a".repeat(32), "s", registrationBody());
    expect(res.status).toBe(400);
    expect(storage.reg).toBeNull();
    expect(net.pushes).toHaveLength(0);
  });

  it("rejects an unknown channel", async () => {
    const res = await session.register("a".repeat(32), "s", registrationBody({ channel: { deviceSerial: "RFX-GW", number: "7" } }));
    expect(res.status).toBe(400);
    expect(storage.reg).toBeNull();
  });

  it("sends an urgent alert once the target is reached", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    now += 30_000;
    net.fahrenheit = 204;
    net.readingAt = "2026-12-15T20:00:20Z";
    await session.tick();
    const last = net.pushes.at(-1)!;
    expect(last.headers["apns-priority"]).toBe("10");
    expect(last.body.aps.alert.title).toBe("Brisket is done");
    expect(last.body.aps["content-state"].targetReachedAt).toBe(toReferenceSeconds(Date.parse("2026-12-15T20:00:20Z")));
  });

  it("does not push unchanged readings until the heartbeat", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    now += 30_000;
    await session.tick();
    expect(net.pushes).toHaveLength(1);
    expect(net.polls.at(-1)!.headers["if-none-match"]).toBe('"v1"');
    now += 120_000;
    await session.tick();
    expect(net.pushes).toHaveLength(2);
  });

  it("stops when APNs says the token is gone", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    now += 30_000;
    net.fahrenheit = 170;
    net.apnsStatus = 410;
    net.apnsReason = "Unregistered";
    await session.tick();
    expect(storage.reg).toBeNull();
    expect(storage.alarm).toBeNull();
  });

  it("keeps relaying when APNs is unreachable", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    const failing = net.fetch;
    net.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      if (String(input).includes("push.apple.com")) throw new TypeError("invalid HTTP version parsed");
      return failing(input, init);
    }) as typeof fetch;
    (session as any).deps.fetch = net.fetch;
    now += 30_000;
    net.fahrenheit = 170;
    await session.tick();
    expect(storage.reg).not.toBeNull();
    expect(storage.alarm).toBe(now + 30_000);
  });

  it("backs off on 429 Retry-After without polling early", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    now += 30_000;
    net.twStatus = 429;
    net.twHeaders = { "retry-after": "90" };
    await session.tick();
    expect(storage.alarm).toBe(now + 90_000);
    const polls = net.polls.length;
    now += 30_000;
    await session.tick();
    expect(net.polls.length).toBe(polls);
  });

  it("requires the bearer secret for updates and deletes", async () => {
    await session.register("a".repeat(32), "s3cret", registrationBody());
    const put = (auth: string, body: unknown) =>
      session.update(new Request("https://relay.test/v1/activities/x", { method: "PUT", headers: { authorization: auth }, body: JSON.stringify(body) }));
    expect((await put("Bearer wrong", { pushToken: "cd".repeat(32) })).status).toBe(401);
    expect((await put("Bearer s3cret", { pushToken: "cd".repeat(32) })).status).toBe(200);
    expect(storage.reg?.pushToken).toBe("cd".repeat(32));

    const del = (auth: string) => session.remove(new Request("https://relay.test/v1/activities/x", { method: "DELETE", headers: { authorization: auth } }));
    expect((await del("Bearer nope")).status).toBe(401);
    expect((await del("Bearer s3cret")).status).toBe(204);
    expect(storage.reg).toBeNull();
  });

  it("ends the activity and forgets everything after the lifetime cap", async () => {
    await session.register("a".repeat(32), "s", registrationBody());
    now += MAX_LIFETIME_MS;
    await session.tick();
    expect(net.pushes.at(-1)!.body.aps.event).toBe("end");
    expect(storage.reg).toBeNull();
  });
});
