// APNs token-based auth + ActivityKit push. Uses only WebCrypto/fetch, so it runs in Workers and Node.

import type { ApnsEnvironment } from "./core";

export interface ApnsCredentials {
  /** Contents of the `AuthKey_XXXXXXXXXX.p8` file (PKCS#8 PEM). A Worker secret; never commit it. */
  privateKeyPem: string;
  keyID: string;
  teamID: string;
}

export const APNS_HOSTS: Record<ApnsEnvironment, string> = {
  development: "https://api.sandbox.push.apple.com",
  production: "https://api.push.apple.com",
};

const b64url = (bytes: ArrayBuffer | Uint8Array): string => {
  const arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = "";
  for (const b of arr) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const b64urlJSON = (v: unknown) => b64url(new TextEncoder().encode(JSON.stringify(v)));

function pemToPkcs8(pem: string): ArrayBuffer {
  const body = pem
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  const raw = atob(body);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out.buffer;
}

/** Apple rejects tokens older than an hour and throttles refreshing more than every 20 minutes. */
const TOKEN_TTL_MS = 50 * 60_000;
let cached: { keyID: string; teamID: string; token: string; issuedAt: number } | null = null;

export async function providerToken(creds: ApnsCredentials, now: number): Promise<string> {
  if (cached && cached.keyID === creds.keyID && cached.teamID === creds.teamID && now - cached.issuedAt < TOKEN_TTL_MS) {
    return cached.token;
  }
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToPkcs8(creds.privateKeyPem),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const signingInput = `${b64urlJSON({ alg: "ES256", kid: creds.keyID })}.${b64urlJSON({
    iss: creds.teamID,
    iat: Math.floor(now / 1000),
  })}`;
  // WebCrypto ECDSA emits raw r||s (IEEE P1363), exactly what JWS ES256 expects.
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(signingInput));
  const token = `${signingInput}.${b64url(sig)}`;
  cached = { keyID: creds.keyID, teamID: creds.teamID, token, issuedAt: now };
  return token;
}

/** Test hook. */
export function resetTokenCache(): void {
  cached = null;
}

export type PushResult =
  | { ok: true; apnsID: string | null }
  /** The token is dead (activity ended, app removed): stop relaying. */
  | { ok: false; gone: true; status: number; reason: string }
  | { ok: false; gone: false; status: number; reason: string };

/** Reasons that mean this token will never work again. */
const TERMINAL_REASONS = new Set(["BadDeviceToken", "Unregistered", "ExpiredToken", "DeviceTokenNotForTopic", "TopicDisallowed"]);

export async function sendLiveActivityPush(args: {
  fetch: typeof fetch;
  creds: ApnsCredentials;
  environment: ApnsEnvironment;
  bundleID: string;
  pushToken: string;
  payload: Record<string, unknown>;
  urgent: boolean;
  now: number;
}): Promise<PushResult> {
  const token = await providerToken(args.creds, args.now);
  let res: Response;
  try {
    res = await args.fetch(`${APNS_HOSTS[args.environment]}/3/device/${args.pushToken}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${token}`,
        "apns-topic": `${args.bundleID}.push-type.liveactivity`,
        "apns-push-type": "liveactivity",
        // 5 = deliver opportunistically (not counted against the frequent-update budget as harshly);
        // 10 = immediately, for alerts like "target reached".
        "apns-priority": args.urgent ? "10" : "5",
        "content-type": "application/json",
      },
      body: JSON.stringify(args.payload),
    });
  } catch (err) {
    // Network failure (or local workerd, which has no HTTP/2 client and APNs is HTTP/2-only).
    return { ok: false, gone: false, status: 0, reason: `network: ${err}` };
  }
  if (res.status === 200) return { ok: true, apnsID: res.headers.get("apns-id") };
  let reason = `HTTP ${res.status}`;
  try {
    const body = (await res.json()) as { reason?: string };
    if (body.reason) reason = body.reason;
  } catch {
    // empty body
  }
  if (reason === "ExpiredProviderToken" || reason === "InvalidProviderToken") resetTokenCache();
  const gone = res.status === 410 || TERMINAL_REASONS.has(reason);
  return { ok: false, gone, status: res.status, reason };
}
