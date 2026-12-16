// OpenMEAT push relay: keeps a Live Activity fresh while the app is suspended.
//
//   POST   /v1/activities        register an activity → { id, secret }
//   PUT    /v1/activities/:id    new push token / fresher state (Bearer secret)
//   DELETE /v1/activities/:id    stop relaying (Bearer secret)
//   GET    /health
//
// Each registration is its own Durable Object, polling ThermoWorks on an alarm loop and pushing
// ActivityKit updates through APNs. Nothing is shared between registrations.

import { DurableObject } from "cloudflare:workers";
import type { Registration } from "./core";
import { RelaySession, type SessionStorage } from "./session";

export interface Env {
  RELAY: DurableObjectNamespace<RelayObject>;
  /** Secrets (`wrangler secret put`), never in wrangler.jsonc or git. */
  APNS_KEY_P8: string;
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
  /** Comma-separated bundle IDs this relay serves. */
  ALLOWED_BUNDLE_IDS: string;
  THERMOWORKS_BASE_URL: string;
}

const KEY = "registration";
const MAX_BODY_BYTES = 8 * 1024;
const ID_PATTERN = /^[0-9a-f]{32}$/;

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

function randomHex(bytes: number): string {
  const buf = crypto.getRandomValues(new Uint8Array(bytes));
  return [...buf].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export class RelayObject extends DurableObject<Env> {
  private session(): RelaySession {
    const storage: SessionStorage = {
      get: async () => (await this.ctx.storage.get<Registration>(KEY)) ?? null,
      put: (reg) => this.ctx.storage.put(KEY, reg),
      clear: async () => {
        await this.ctx.storage.deleteAlarm();
        await this.ctx.storage.deleteAll();
      },
      setAlarm: (at) => this.ctx.storage.setAlarm(at),
    };
    return new RelaySession({
      storage,
      fetch: (input, init) => fetch(input, init),
      now: () => Date.now(),
      apns: { privateKeyPem: this.env.APNS_KEY_P8, keyID: this.env.APNS_KEY_ID, teamID: this.env.APNS_TEAM_ID },
      thermoworksBaseURL: this.env.THERMOWORKS_BASE_URL,
      allowedBundleIDs: this.env.ALLOWED_BUNDLE_IDS.split(",").map((s) => s.trim()).filter(Boolean),
      // Never log tokens, keys or temperatures' owners; ids are random.
      log: (msg) => console.log(msg),
    });
  }

  async register(id: string, secret: string, body: unknown): Promise<Response> {
    return this.session().register(id, secret, body);
  }

  async update(request: Request): Promise<Response> {
    return this.session().update(request);
  }

  async remove(request: Request): Promise<Response> {
    return this.session().remove(request);
  }

  async alarm(): Promise<void> {
    await this.session().tick();
  }
}

async function readJSON(request: Request): Promise<unknown | Response> {
  const length = Number(request.headers.get("content-length") ?? "0");
  if (length > MAX_BODY_BYTES) return json(413, { error: "body too large" });
  const text = await request.text();
  if (text.length > MAX_BODY_BYTES) return json(413, { error: "body too large" });
  try {
    return JSON.parse(text);
  } catch {
    return json(400, { error: "invalid JSON" });
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "");

    if (path === "/health" && request.method === "GET") {
      const configured = Boolean(env.APNS_KEY_P8 && env.APNS_KEY_ID && env.APNS_TEAM_ID);
      return json(configured ? 200 : 503, { ok: configured });
    }

    if (path === "/v1/activities" && request.method === "POST") {
      const body = await readJSON(request);
      if (body instanceof Response) return body;
      const id = randomHex(16);
      const secret = randomHex(32);
      return env.RELAY.get(env.RELAY.idFromName(id)).register(id, secret, body);
    }

    const match = path.match(/^\/v1\/activities\/([^/]+)$/);
    if (match) {
      const id = match[1];
      if (!ID_PATTERN.test(id)) return json(404, { error: "not found" });
      const stub = env.RELAY.get(env.RELAY.idFromName(id));
      if (request.method === "PUT") {
        const length = Number(request.headers.get("content-length") ?? "0");
        if (length > MAX_BODY_BYTES) return json(413, { error: "body too large" });
        return stub.update(request);
      }
      if (request.method === "DELETE") return stub.remove(request);
      return json(405, { error: "method not allowed" });
    }

    return json(404, { error: "not found" });
  },
} satisfies ExportedHandler<Env>;
