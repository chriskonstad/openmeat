import { describe, expect, it } from "vitest";
import {
  applyReading,
  buildPayload,
  clampPollSeconds,
  findReading,
  fromReferenceSeconds,
  HEARTBEAT_MS,
  parseRegistration,
  toCelsius,
  toReferenceSeconds,
  type ContentState,
} from "../src/core";

const NOW = Date.parse("2026-12-15T20:00:00Z");

const devicesBody = {
  devices: [
    {
      id: "dev-a",
      serial: "RFX-GW",
      lastSeen: "2026-12-15T19:59:40Z",
      channels: [
        { id: "0", number: 0, value: 165.2, units: "F", lastTelemetrySaved: "2026-12-15T19:59:30Z" },
        { id: "1", number: 1, value: 107.0, units: "C", lastTelemetrySaved: "2026-12-15T19:59:30Z" },
        { id: "hum", value: 40, units: "%" },
      ],
    },
    { id: "no-serial", serial: null, channels: [{ id: "x", value: 20, units: "C" }] },
  ],
};

const baseState = (over: Partial<ContentState> = {}): ContentState => ({
  probeLabel: "Brisket",
  currentCelsius: 70,
  targetCelsius: 95,
  startCelsius: 5,
  eta: toReferenceSeconds(NOW + 3600_000),
  targetReachedAt: null,
  status: null,
  unit: "F",
  updatedAt: toReferenceSeconds(NOW - 120_000),
  isDataStale: false,
  isEnded: false,
  ...over,
});

describe("unit conversion and lookup", () => {
  it("converts F and C, rejects other units", () => {
    expect(toCelsius(212, "F")).toBeCloseTo(100);
    expect(toCelsius(50, "c")).toBe(50);
    expect(toCelsius(40, "%")).toBeNull();
  });

  it("matches serial/number like the app, falling back to id", () => {
    const r = findReading(devicesBody, { deviceSerial: "RFX-GW", number: "0" });
    expect(r?.celsius).toBeCloseTo((165.2 - 32) * (5 / 9));
    expect(r?.readingAt).toBe(Date.parse("2026-12-15T19:59:30Z"));
    expect(findReading(devicesBody, { deviceSerial: "no-serial", number: "x" })?.celsius).toBe(20);
    expect(findReading(devicesBody, { deviceSerial: "RFX-GW", number: "hum" })?.celsius).toBeNull();
    expect(findReading(devicesBody, { deviceSerial: "RFX-GW", number: "9" })).toBeNull();
    expect(findReading({ nope: true }, { deviceSerial: "RFX-GW", number: "0" })).toBeNull();
  });

  it("round-trips Swift reference-date seconds", () => {
    expect(toReferenceSeconds(Date.parse("2001-01-01T00:00:00Z"))).toBe(0);
    expect(fromReferenceSeconds(toReferenceSeconds(NOW))).toBe(NOW);
  });
});

describe("applyReading", () => {
  it("patches temperature and updatedAt, keeps the app's ETA, and pushes on change", () => {
    const reg = { state: baseState(), lastPushAt: NOW - 10_000, lastReadingAt: null };
    const out = applyReading(reg, { celsius: 74.04, readingAt: NOW - 30_000 }, NOW);
    expect(out.state.currentCelsius).toBe(74);
    expect(out.state.updatedAt).toBe(toReferenceSeconds(NOW - 30_000));
    expect(out.state.eta).toBe(reg.state.eta);
    expect(out.state.isDataStale).toBe(false);
    expect(out.push).toBe(true);
    expect(out.alert).toBeNull();
  });

  it("skips unchanged readings until the heartbeat", () => {
    const state = baseState({ currentCelsius: 74, updatedAt: toReferenceSeconds(NOW - 30_000) });
    const reading = { celsius: 74, readingAt: NOW - 30_000 };
    expect(applyReading({ state, lastPushAt: NOW - 60_000, lastReadingAt: NOW - 30_000 }, reading, NOW).push).toBe(false);
    expect(applyReading({ state, lastPushAt: NOW - HEARTBEAT_MS, lastReadingAt: NOW - 30_000 }, reading, NOW).push).toBe(true);
  });

  it("flags stale data when the probe stops reporting", () => {
    const out = applyReading({ state: baseState(), lastPushAt: NOW, lastReadingAt: null }, { celsius: 70, readingAt: NOW - 6 * 60_000 }, NOW);
    expect(out.state.isDataStale).toBe(true);
    expect(out.push).toBe(true);
  });

  it("alerts once when the target is reached", () => {
    const reg = { state: baseState(), lastPushAt: NOW, lastReadingAt: null };
    const out = applyReading(reg, { celsius: 95.3, readingAt: NOW - 10_000 }, NOW);
    expect(out.state.targetReachedAt).toBe(toReferenceSeconds(NOW - 10_000));
    expect(out.state.eta).toBeNull();
    expect(out.alert).toEqual({ title: "Brisket is done", body: "Reached 203°F target." });
    expect(out.urgent).toBe(true);
    const again = applyReading({ ...reg, state: out.state }, { celsius: 96, readingAt: NOW }, NOW + 30_000);
    expect(again.alert).toBeNull();
  });

  it("never moves updatedAt backwards", () => {
    const state = baseState({ updatedAt: toReferenceSeconds(NOW) });
    const out = applyReading({ state, lastPushAt: NOW, lastReadingAt: null }, { celsius: 71, readingAt: NOW - 60_000 }, NOW);
    expect(out.state.updatedAt).toBe(toReferenceSeconds(NOW));
  });
});

describe("payload and validation", () => {
  it("builds an ActivityKit payload", () => {
    const p = buildPayload(baseState(), NOW, { alert: { title: "t", body: "b" } }) as { aps: Record<string, unknown> };
    expect(p.aps.event).toBe("update");
    expect(p.aps.timestamp).toBe(NOW / 1000);
    expect(p.aps["stale-date"]).toBe(NOW / 1000 + 180);
    expect(p.aps.alert).toEqual({ title: "t", body: "b", sound: "default" });
    const end = buildPayload(baseState(), NOW, { event: "end", dismissAt: NOW + 60_000 }) as { aps: Record<string, unknown> };
    expect(end.aps["dismissal-date"]).toBe(NOW / 1000 + 60);
  });

  it("validates registrations", () => {
    const good = {
      pushToken: "AB".repeat(32),
      apnsEnvironment: "development",
      thermoworksApiKey: "twk_test_123456",
      channel: { deviceSerial: "RFX-GW", number: "0" },
      bundleID: "org.openmeat.OpenMEAT",
      state: baseState(),
      pollSeconds: 5,
    };
    const parsed = parseRegistration(good, ["org.openmeat.OpenMEAT"]);
    expect("error" in parsed).toBe(false);
    if (!("error" in parsed)) {
      expect(parsed.pushToken).toBe("ab".repeat(32));
      expect(parsed.pollSeconds).toBe(20);
    }
    expect(parseRegistration({ ...good, bundleID: "com.evil" }, ["org.openmeat.OpenMEAT"])).toEqual({ error: "bundleID not allowed" });
    expect(parseRegistration({ ...good, pushToken: "zz" }, ["org.openmeat.OpenMEAT"])).toHaveProperty("error");
    expect(parseRegistration({ ...good, state: { ...baseState(), probeLabel: "x".repeat(3000) } }, ["org.openmeat.OpenMEAT"])).toEqual({ error: "state too large" });
    expect(clampPollSeconds(undefined)).toBe(30);
    expect(clampPollSeconds(1e9)).toBe(300);
  });
});
