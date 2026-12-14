/**
 * yeastar-webhook request handling, separated from I/O so it can be tested.
 *
 * Contract:
 *   POST only. Body <= MAX_BODY_BYTES.
 *   Secret missing in the environment  -> 503, nothing stored (fail closed:
 *                                         a misconfiguration is never permission
 *                                         to accept unsigned input).
 *   X-Signature missing or wrong       -> 401. Nothing stored, unless the debug
 *                                         flag storeInvalid is on (see below).
 *   Valid signature                    -> one INSERT ... ON CONFLICT DO NOTHING,
 *                                         then 200. A PBX retry of the same body
 *                                         is a no-op and still gets 200.
 *   Store failure                      -> 500, so the PBX retries (Yeastar resends
 *                                         on any non-2xx per its Retry Count).
 *
 * No business logic here. The response body is a tiny JSON ack; no payload
 * content is echoed and no payload content is logged.
 */
import { sha256Hex, verifyYeastarSignature } from '../_shared/yeastarSignature.ts';
import { parseYeastarEvent } from '../_shared/yeastarEvent.ts';

export const MAX_BODY_BYTES = 256 * 1024;

export interface PbxEventRow {
  eventType: number | null;
  callId: string | null;
  payload: unknown;
  signatureValid: boolean;
  bodySha256: string;
}

export interface HandlerDeps {
  /** YEASTAR_WEBHOOK_SECRET; empty/undefined means not configured. */
  secret: string | undefined;
  /**
   * Debug aid, default OFF (env YEASTAR_STORE_INVALID_SIGNATURES = "true").
   * When on, a request with a bad signature still gets 401 but is stored with
   * signature_valid = false, so a mismatch between the docs and what the PBX
   * really signs can be diagnosed from the stored body. Leave it off in normal
   * running: it lets anyone on the internet write rows.
   */
  storeInvalid: boolean;
  /** Inserts one row; returns true if inserted, false if it was a duplicate. */
  insert: (row: PbxEventRow) => Promise<boolean>;
  log?: (msg: string, fields: Record<string, unknown>) => void;
}

const json = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

async function readBody(req: Request): Promise<Uint8Array<ArrayBuffer> | null> {
  const declared = Number(req.headers.get('content-length') ?? '0');
  if (declared > MAX_BODY_BYTES) return null;
  const buf = new Uint8Array(await req.arrayBuffer());
  return buf.byteLength > MAX_BODY_BYTES ? null : buf;
}

export function createHandler(deps: HandlerDeps): (req: Request) => Promise<Response> {
  const log = deps.log ?? ((msg, fields) => console.log(JSON.stringify({ msg, ...fields })));

  return async (req: Request): Promise<Response> => {
    if (req.method !== 'POST') return json(405, { error: 'method_not_allowed' });
    if (!deps.secret) {
      log('yeastar_webhook_unconfigured', {});
      return json(503, { error: 'not_configured' });
    }

    const raw = await readBody(req);
    if (raw === null) return json(413, { error: 'body_too_large' });

    const valid = await verifyYeastarSignature(raw, req.headers.get('x-signature'), deps.secret);
    if (!valid && !deps.storeInvalid) {
      log('yeastar_webhook_bad_signature', {
        bytes: raw.byteLength, has_header: req.headers.has('x-signature'),
      });
      return json(401, { error: 'invalid_signature' });
    }

    const text = new TextDecoder().decode(raw);
    const parsed = parseYeastarEvent(text);
    const row: PbxEventRow = {
      eventType: parsed.eventType,
      callId: parsed.callId,
      payload: parsed.payload,
      signatureValid: valid,
      bodySha256: await sha256Hex(raw),
    };

    let inserted: boolean;
    try {
      inserted = await deps.insert(row);
    } catch (e) {
      log('yeastar_webhook_store_failed', {
        error: e instanceof Error ? e.name : 'unknown', event_type: row.eventType,
      });
      // An invalid-signature debug row is best-effort; still answer 401 below.
      if (!valid) return json(401, { error: 'invalid_signature' });
      return json(500, { error: 'store_failed' });
    }

    log(valid ? 'yeastar_webhook_stored' : 'yeastar_webhook_bad_signature_stored', {
      event_type: row.eventType, duplicate: !inserted, bytes: raw.byteLength,
    });
    if (!valid) return json(401, { error: 'invalid_signature' });
    return json(200, { status: 'ok', duplicate: !inserted });
  };
}
