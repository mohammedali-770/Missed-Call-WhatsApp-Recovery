/**
 * Yeastar P-Series webhook signature verification.
 *
 * Per the Yeastar P-Series Appliance Edition developer guide, "Monitor Events
 * via Webhook" (read 2026-12-14): compute "an HMAC-SHA256 signature of the
 * received raw message body using the key, Base64-encode the result, and
 * compare it with the signature in the `X-Signature` header."
 *
 * So: signed string = the raw body bytes ONLY (no timestamp, no separator),
 * key = the 32-character secret the PBX generates, output = standard Base64,
 * no prefix. The docs give no replay/timestamp guidance and no worked example,
 * which is why Phase 1 step 5 confirms this against real signed requests.
 *
 * Web-standard APIs only (crypto.subtle, TextEncoder, btoa): runs in Deno and
 * in any test runner.
 */

const enc = new TextEncoder();

function toBase64(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin);
}

/** Base64(HMAC-SHA256(secret, body)). `body` must be the exact bytes received. */
export async function yeastarSignature(body: Uint8Array<ArrayBuffer>, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
  );
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, body));
  return toBase64(mac);
}

/** Constant-time string comparison (length leak only). */
export function timingSafeEqual(a: string, b: string): boolean {
  const x = enc.encode(a);
  const y = enc.encode(b);
  let diff = x.length ^ y.length;
  const n = Math.max(x.length, y.length);
  for (let i = 0; i < n; i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

/**
 * True only when `header` is exactly the expected signature for `body`.
 * Surrounding whitespace in the header is tolerated; nothing else is.
 * An empty secret or header never verifies.
 */
export async function verifyYeastarSignature(
  body: Uint8Array<ArrayBuffer>, header: string | null, secret: string,
): Promise<boolean> {
  if (!secret || !header) return false;
  const expected = await yeastarSignature(body, secret);
  return timingSafeEqual(header.trim(), expected);
}

/** Lowercase hex SHA-256 of the raw body: the idempotency key. */
export async function sha256Hex(body: Uint8Array<ArrayBuffer>): Promise<string> {
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', body));
  return Array.from(d, (b) => b.toString(16).padStart(2, '0')).join('');
}
