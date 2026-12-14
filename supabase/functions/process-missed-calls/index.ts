// process-missed-calls — run by pg_cron every minute (see the telephony_cron
// migration). verify_jwt = false: the caller is authenticated by X-Cron-Secret,
// compared in constant time with PROCESS_MISSED_CALLS_SECRET. Missing secret ->
// 503 (fail closed).
//
// Env / secrets:
//   PROCESS_MISSED_CALLS_SECRET  required; same value as Vault 'mcwr_process_secret'
//   WHATSAPP_ACCESS_TOKEN        required for live sends (not read in dry run)
//   WHATSAPP_PHONE_NUMBER_ID     required for live sends
//   WHATSAPP_GRAPH_VERSION       optional, default v25.0 (what SMA runs)
//   WHATSAPP_GRAPH_BASE          optional, default https://graph.facebook.com
//                                (overridden only by the local concurrency test)
//   ORDER_LOOKUP_URL/_TOKEN      optional; no order source is connected yet (see
//                                _shared/orderLookup.ts). Used before sending and
//                                for recovery attribution afterwards.
//   SUPABASE_DB_URL              provided by Supabase
import postgres from 'npm:postgres@3.4.5';
import { timingSafeEqual } from '../_shared/yeastarSignature.ts';
import { createOrderLister, createOrderLookup, type SmaOrder } from '../_shared/orderLookup.ts';
import { classifySendResponse, sanitizeProviderResponse } from '../_shared/whatsapp.ts';
import { attributeBatch, type AttributionDue, type ClaimedRow, type Completion, processBatch, type SendResult } from './processor.ts';

const SEND_TIMEOUT_MS = 10_000;

let sql: ReturnType<typeof postgres> | null = null;
function db() {
  if (!sql) {
    const url = Deno.env.get('SUPABASE_DB_URL');
    if (!url) throw new Error('SUPABASE_DB_URL missing');
    sql = postgres(url, { max: 2, prepare: false, idle_timeout: 20, connect_timeout: 5 });
  }
  return sql;
}

const claim = async (limit: number) =>
  (await db()`select * from telephony.claim_due(${limit})`) as unknown as ClaimedRow[];

async function complete(c: Completion): Promise<string | null> {
  const s = db();
  const [r] = await s`
    select telephony.complete_send(
      ${c.missedCallId}, ${c.claimToken}::uuid, ${c.outcome}, ${c.dryRun}, ${c.orderCheck},
      ${c.request ? s.json(c.request as never) : null}, ${c.httpStatus ?? null},
      ${c.waMessageId ?? null}, ${c.errorCode ?? null}, ${c.errorMessage ?? null}) as status`;
  return r?.status ?? null;
}

async function send(body: Record<string, unknown>): Promise<SendResult> {
  const token = Deno.env.get('WHATSAPP_ACCESS_TOKEN');
  const phoneId = Deno.env.get('WHATSAPP_PHONE_NUMBER_ID');
  if (!token || !phoneId) {
    return { outcome: 'permanent_error', httpStatus: null, waMessageId: null, errorCode: 'not_configured', errorMessage: 'WhatsApp credentials not set' };
  }
  const base = Deno.env.get('WHATSAPP_GRAPH_BASE') ?? 'https://graph.facebook.com';
  const version = Deno.env.get('WHATSAPP_GRAPH_VERSION') ?? 'v25.0';
  let resp: Response;
  try {
    resp = await fetch(`${base}/${version}/${phoneId}/messages`, {
      method: 'POST',
      headers: { 'Authorization': `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(SEND_TIMEOUT_MS),
    });
  } catch (e) {
    // No response: Meta may still deliver. Ambiguous -> never retried.
    return { outcome: 'ambiguous', httpStatus: null, waMessageId: null, errorCode: 'network_error', errorMessage: e instanceof Error ? e.name : 'send failed' };
  }
  const parsed = await resp.json().catch(() => ({}));
  const s = sanitizeProviderResponse(parsed);
  return {
    outcome: classifySendResponse(resp.status, s),
    httpStatus: resp.status, waMessageId: s.message_id, errorCode: s.error_code, errorMessage: s.error_message,
  };
}

const lookupCfg = { url: Deno.env.get('ORDER_LOOKUP_URL'), token: Deno.env.get('ORDER_LOOKUP_TOKEN') };
const lookupOrder = createOrderLookup(lookupCfg);
const listOrders = createOrderLister(lookupCfg);

const attributionDue = async (limit: number) =>
  (await db()`select * from telephony.attribution_due(${limit})`) as unknown as AttributionDue[];

async function recordAttribution(missedCallId: number, orders: SmaOrder[]): Promise<number> {
  const s = db();
  const [r] = await s`select telephony.record_attribution(${missedCallId}, ${s.json(orders as never)}) as n`;
  return Number(r?.n ?? 0);
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return Response.json({ error: 'method_not_allowed' }, { status: 405 });
  const secret = Deno.env.get('PROCESS_MISSED_CALLS_SECRET');
  if (!secret) return Response.json({ error: 'not_configured' }, { status: 503 });
  if (!timingSafeEqual(req.headers.get('x-cron-secret') ?? '', secret)) {
    return Response.json({ error: 'unauthorized' }, { status: 401 });
  }
  try {
    const summary = await processBatch({ claim, complete, lookupOrder, send });
    // Attribution never blocks sending: it runs after, and its failure is logged only.
    let attribution: unknown = null;
    try {
      attribution = await attributeBatch({ due: attributionDue, listOrders, record: recordAttribution });
    } catch (e) {
      console.error(JSON.stringify({ msg: 'attribution_failed', error: e instanceof Error ? e.message.slice(0, 200) : 'unknown' }));
    }
    return Response.json({ status: 'ok', ...summary, attribution });
  } catch (e) {
    console.error(JSON.stringify({ msg: 'process_missed_calls_failed', error: e instanceof Error ? e.message.slice(0, 200) : 'unknown' }));
    return Response.json({ error: 'run_failed' }, { status: 500 });
  }
});
