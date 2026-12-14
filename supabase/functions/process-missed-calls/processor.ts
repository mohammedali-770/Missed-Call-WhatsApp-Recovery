/**
 * One processing run: claim due missed calls, check each, send (or log a dry
 * run), record the outcome. All locking and state rules live in SQL
 * (telephony.claim_due / complete_send); this file only orders the steps.
 *
 * Per claimed row:
 *   1. SMA order lookup        ordered -> 'ordered' (cancelled)
 *   2. build the request       (the exact Graph body; logged in dry run)
 *   3. dry_run                 -> 'dry_run' (skipped), nothing is sent
 *   4. lookup unavailable and order_check_required -> 'order_check_unavailable'
 *   5. send                    -> sent | retryable_error | permanent_error | ambiguous
 *
 * If complete_send itself fails after a real send, the row stays 'sending' and
 * claim_due sweeps it to 'failed' (ambiguous) after 10 minutes. It is never
 * re-sent.
 */
import { buildTemplateMessage, renderUrlParam, type SendOutcome } from '../_shared/whatsapp.ts';
import type { OrderCheck, SmaOrder } from '../_shared/orderLookup.ts';

export interface ClaimedRow {
  missed_call_id: number;
  claim_token: string;
  attempt_no: number;
  caller_e164: string;
  called_at: Date;
  dry_run: boolean;
  order_check_required: boolean;
  template_name: string | null;
  template_lang: string;
  template_url_param: string | null;
}

export type CompleteOutcome =
  | SendOutcome | 'dry_run' | 'ordered' | 'order_check_unavailable' | 'not_configured';

export interface Completion {
  missedCallId: number;
  claimToken: string;
  outcome: CompleteOutcome;
  dryRun: boolean;
  orderCheck: OrderCheck | null;
  request: Record<string, unknown> | null;
  httpStatus?: number | null;
  waMessageId?: string | null;
  errorCode?: string | null;
  errorMessage?: string | null;
}

export interface SendResult {
  outcome: SendOutcome;
  httpStatus: number | null;
  waMessageId: string | null;
  errorCode: string | null;
  errorMessage: string | null;
}

export interface ProcessorDeps {
  claim: (limit: number) => Promise<ClaimedRow[]>;
  complete: (c: Completion) => Promise<string | null>;
  lookupOrder: (phoneE164: string, since: Date) => Promise<OrderCheck>;
  send: (body: Record<string, unknown>) => Promise<SendResult>;
  log?: (msg: string, fields: Record<string, unknown>) => void;
}

export interface RunSummary {
  claimed: number;
  outcomes: Record<string, number>;
  completeFailures: number;
}

/** Last 4 digits only, for logs. */
const mask = (e164: string) => '…' + e164.slice(-4);

export async function processBatch(deps: ProcessorDeps, limit = 20): Promise<RunSummary> {
  const log = deps.log ?? ((msg, f) => console.log(JSON.stringify({ msg, ...f })));
  const rows = await deps.claim(limit);
  const summary: RunSummary = { claimed: rows.length, outcomes: {}, completeFailures: 0 };

  for (const row of rows) {
    const base = { missedCallId: row.missed_call_id, claimToken: row.claim_token, dryRun: row.dry_run };
    let c: Completion;

    const order = await deps.lookupOrder(row.caller_e164, new Date(row.called_at));
    const request = row.template_name
      ? buildTemplateMessage({
        toE164: row.caller_e164,
        templateName: row.template_name,
        langCode: row.template_lang,
        urlButtonParam: renderUrlParam(row.template_url_param, row.missed_call_id),
      })
      : null;

    if (order === 'ordered') {
      c = { ...base, outcome: 'ordered', orderCheck: order, request: null };
    } else if (row.dry_run) {
      c = { ...base, outcome: 'dry_run', orderCheck: order, request };
    } else if (order === 'unavailable' && row.order_check_required) {
      c = { ...base, outcome: 'order_check_unavailable', orderCheck: order, request: null };
    } else if (!request) {
      c = { ...base, outcome: 'not_configured', orderCheck: order, request: null };
    } else {
      const r = await deps.send(request);
      c = {
        ...base, outcome: r.outcome, orderCheck: order, request,
        httpStatus: r.httpStatus, waMessageId: r.waMessageId,
        errorCode: r.errorCode, errorMessage: r.errorMessage,
      };
    }

    let status: string | null = null;
    try {
      status = await deps.complete(c);
    } catch (e) {
      summary.completeFailures += 1;
      log('process_missed_calls_complete_failed', {
        missed_call_id: row.missed_call_id, outcome: c.outcome, error: e instanceof Error ? e.message.slice(0, 200) : 'unknown',
      });
    }
    summary.outcomes[c.outcome] = (summary.outcomes[c.outcome] ?? 0) + 1;
    log('process_missed_calls_row', {
      missed_call_id: row.missed_call_id, attempt: row.attempt_no, to: mask(row.caller_e164),
      dry_run: row.dry_run, order_check: order, outcome: c.outcome, new_status: status,
    });
  }
  return summary;
}

// ---------------------------------------------------------------------------
// Phase 5: recovery attribution. For messages whose 2-hour window has closed,
// copy the number's SMA orders in that window. 'unavailable' leaves the row
// for the next run.
// ---------------------------------------------------------------------------
export interface AttributionDue {
  missed_call_id: number;
  caller_e164: string;
  window_start: Date;
  window_end: Date;
}

export interface AttributionDeps {
  due: (limit: number) => Promise<AttributionDue[]>;
  listOrders: (phoneE164: string, since: Date, until: Date) => Promise<SmaOrder[] | 'unavailable'>;
  record: (missedCallId: number, orders: SmaOrder[]) => Promise<number>;
  log?: (msg: string, fields: Record<string, unknown>) => void;
}

export interface AttributionSummary { due: number; attributed: number; unavailable: number; orders: number }

export async function attributeBatch(deps: AttributionDeps, limit = 20): Promise<AttributionSummary> {
  const log = deps.log ?? ((msg, f) => console.log(JSON.stringify({ msg, ...f })));
  const rows = await deps.due(limit);
  const s: AttributionSummary = { due: rows.length, attributed: 0, unavailable: 0, orders: 0 };
  for (const r of rows) {
    const orders = await deps.listOrders(r.caller_e164, new Date(r.window_start), new Date(r.window_end));
    if (orders === 'unavailable') { s.unavailable += 1; continue; }
    try {
      s.orders += await deps.record(r.missed_call_id, orders);
      s.attributed += 1;
    } catch (e) {
      log('attribution_record_failed', { missed_call_id: r.missed_call_id, error: e instanceof Error ? e.message.slice(0, 200) : 'unknown' });
    }
  }
  return s;
}
