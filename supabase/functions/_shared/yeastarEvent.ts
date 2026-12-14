/**
 * Minimal, defensive parsing of a Yeastar webhook body: enough to fill the
 * indexed columns (event_type, call_id). The full body is always stored as-is
 * in `payload`; no business meaning is derived here (Phase 1 = capture only).
 *
 * Documented envelope (event pages, Yeastar P-Series developer guide):
 *   { "type": <Integer event id>, "sn": <PBX serial>, "msg": <Object | String> }
 * `msg` is an object for 30012 / 30026 / 30039, but the 30011 example shows it
 * as a JSON-encoded string, so a string msg is parsed when it is valid JSON.
 * The PBX's "send test" button posts a different shape:
 *   { "event": "test", "message": "This is a webhook connectivity test." }
 * which has no `type`, so event_type stays null for it.
 */

export interface ParsedEvent {
  /** The parsed JSON body, or { _unparsed: <text> } when the body is not JSON. */
  payload: unknown;
  eventType: number | null;
  callId: string | null;
}

function isObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function toEventType(v: unknown): number | null {
  const n = typeof v === 'string' && v.trim() !== '' ? Number(v) : v;
  return typeof n === 'number' && Number.isInteger(n) && n >= 0 && n <= 2_147_483_647 ? n : null;
}

function toId(v: unknown): string | null {
  if (typeof v === 'number' && Number.isFinite(v)) return String(v);
  if (typeof v !== 'string') return null;
  const s = v.trim();
  return s && s.length <= 128 ? s : null;
}

export function parseYeastarEvent(text: string): ParsedEvent {
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    return { payload: { _unparsed: text }, eventType: null, callId: null };
  }
  if (!isObject(body)) return { payload: body, eventType: null, callId: null };

  let msg: unknown = body.msg;
  if (typeof msg === 'string') {
    try { msg = JSON.parse(msg); } catch { /* keep as string */ }
  }

  // `call_id` is documented on 30011, 30012 and 30026. 30039 (timeline) has no
  // call_id; its `uid` is the CDR id, which is not the same thing, so it is NOT
  // used as call_id here. Which id links the events is settled with real data.
  const callId = isObject(msg) ? toId(msg.call_id) : null;
  return { payload: body, eventType: toEventType(body.type), callId };
}
