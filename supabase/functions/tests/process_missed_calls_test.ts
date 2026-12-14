import { assertEquals } from 'jsr:@std/assert@1';
import { buildTemplateMessage, classifySendResponse, renderUrlParam, sanitizeProviderResponse } from '../_shared/whatsapp.ts';
import { createOrderLookup } from '../_shared/orderLookup.ts';
import { type ClaimedRow, type Completion, processBatch, type SendResult } from '../process-missed-calls/processor.ts';

const quiet = () => {};

function row(over: Partial<ClaimedRow> = {}): ClaimedRow {
  return {
    missed_call_id: 7, claim_token: 'tok', attempt_no: 1, caller_e164: '+966501234567',
    called_at: new Date('2026-12-14T10:00:00Z'), dry_run: true, order_check_required: true,
    template_name: 'missed_call_ar', template_lang: 'ar', template_url_param: null, ...over,
  };
}

function harness(rows: ClaimedRow[], order: 'no_order' | 'ordered' | 'unavailable', sendResult?: SendResult) {
  const completions: Completion[] = [];
  const sends: Record<string, unknown>[] = [];
  return {
    completions, sends,
    deps: {
      claim: () => Promise.resolve(rows),
      complete: (c: Completion) => { completions.push(c); return Promise.resolve('x'); },
      lookupOrder: () => Promise.resolve(order),
      send: (b: Record<string, unknown>) => {
        sends.push(b);
        return Promise.resolve(sendResult ?? { outcome: 'sent' as const, httpStatus: 200, waMessageId: 'wamid.1', errorCode: null, errorMessage: null });
      },
      log: quiet,
    },
  };
}

Deno.test('template body: same envelope as SMA, static button sends no components', () => {
  assertEquals(buildTemplateMessage({ toE164: '+966501234567', templateName: 't', langCode: 'ar', urlButtonParam: null }), {
    messaging_product: 'whatsapp', recipient_type: 'individual', to: '966501234567', type: 'template',
    template: { name: 't', language: { code: 'ar' } },
  });
  const dyn = buildTemplateMessage({ toE164: '+966501234567', templateName: 't', langCode: 'ar', urlButtonParam: renderUrlParam('mc-{id}', 42) });
  assertEquals((dyn.template as Record<string, unknown>).components, [
    { type: 'button', sub_type: 'url', index: '0', parameters: [{ type: 'text', text: 'mc-42' }] },
  ]);
});

Deno.test('response classification', () => {
  const ok = sanitizeProviderResponse({ messages: [{ id: 'wamid.A' }] });
  assertEquals(classifySendResponse(200, ok), 'sent');
  assertEquals(classifySendResponse(200, sanitizeProviderResponse({})), 'ambiguous');
  assertEquals(classifySendResponse(429, sanitizeProviderResponse({ error: { code: 130429 } })), 'retryable_error');
  assertEquals(classifySendResponse(503, sanitizeProviderResponse({})), 'retryable_error');
  assertEquals(classifySendResponse(400, sanitizeProviderResponse({ error: { code: 131016 } })), 'retryable_error');
  assertEquals(classifySendResponse(400, sanitizeProviderResponse({ error: { code: 131026, message: 'undeliverable' } })), 'permanent_error');
  assertEquals(classifySendResponse(400, sanitizeProviderResponse({ error: { code: 131049 } })), 'permanent_error');
  assertEquals(classifySendResponse(401, sanitizeProviderResponse({ error: { code: 190 } })), 'permanent_error');
});

Deno.test('dry run: never sends, logs the exact request', async () => {
  const h = harness([row()], 'unavailable');
  const s = await processBatch(h.deps);
  assertEquals(h.sends.length, 0);
  assertEquals(s.outcomes, { dry_run: 1 });
  assertEquals(h.completions[0].orderCheck, 'unavailable');
  assertEquals((h.completions[0].request as Record<string, unknown>).to, '966501234567');
});

Deno.test('ordered after the call -> cancelled, no send (dry run or live)', async () => {
  for (const dry_run of [true, false]) {
    const h = harness([row({ dry_run })], 'ordered');
    await processBatch(h.deps);
    assertEquals([h.sends.length, h.completions[0].outcome], [0, 'ordered']);
  }
});

Deno.test('live: order lookup unavailable + required -> not sent; not required -> sent', async () => {
  let h = harness([row({ dry_run: false })], 'unavailable');
  await processBatch(h.deps);
  assertEquals([h.sends.length, h.completions[0].outcome], [0, 'order_check_unavailable']);
  h = harness([row({ dry_run: false, order_check_required: false })], 'unavailable');
  await processBatch(h.deps);
  assertEquals([h.sends.length, h.completions[0].outcome, h.completions[0].waMessageId], [1, 'sent', 'wamid.1']);
});

Deno.test('live: send result is passed through; complete failure is counted, not thrown', async () => {
  const h = harness([row({ dry_run: false })], 'no_order',
    { outcome: 'retryable_error', httpStatus: 503, waMessageId: null, errorCode: '131016', errorMessage: 'x' });
  h.deps.complete = () => Promise.reject(new Error('db down'));
  const s = await processBatch(h.deps);
  assertEquals([h.sends.length, s.completeFailures, s.outcomes.retryable_error], [1, 1, 1]);
});

Deno.test('order lookup: not configured / bad answer -> unavailable; boolean honoured', async () => {
  assertEquals(await createOrderLookup({ url: undefined, token: undefined })('+966501234567', new Date()), 'unavailable');
  const mk = (status: number, body: unknown) => createOrderLookup({
    url: 'http://x', token: 't', fetchImpl: () => Promise.resolve(new Response(JSON.stringify(body), { status })),
  });
  assertEquals(await mk(200, { has_order: true })('+966501234567', new Date()), 'ordered');
  assertEquals(await mk(200, { has_order: false })('+966501234567', new Date()), 'no_order');
  assertEquals(await mk(200, { has_order: 'yes' })('+966501234567', new Date()), 'unavailable');
  assertEquals(await mk(500, {})('+966501234567', new Date()), 'unavailable');
  const throwing = createOrderLookup({ url: 'http://x', token: 't', fetchImpl: () => Promise.reject(new Error('down')) });
  assertEquals(await throwing('+966501234567', new Date()), 'unavailable');
});

// ---- Phase 5: attribution ----------------------------------------------------
import { createOrderLister, type SmaOrder } from '../_shared/orderLookup.ts';
import { attributeBatch } from '../process-missed-calls/processor.ts';

Deno.test('order lister: valid list parsed; malformed or unavailable -> unavailable', async () => {
  const mk = (status: number, body: unknown) => createOrderLister({
    url: 'http://x', token: 't', fetchImpl: () => Promise.resolve(new Response(JSON.stringify(body), { status })),
  });
  const d = new Date('2026-12-10T10:00:00Z');
  assertEquals(await mk(200, { has_order: true, orders: [{ order_ref: 'o1', order_number: 'SM-1', created_at: '2026-12-10T10:30:00Z', total: 52.5, status: 'delivered' }] })('+966500000001', d, d),
    [{ order_ref: 'o1', order_number: 'SM-1', created_at: '2026-12-10T10:30:00Z', total: 52.5, status: 'delivered' }]);
  assertEquals(await mk(200, { has_order: false, orders: [] })('+966500000001', d, d), []);
  assertEquals(await mk(200, { has_order: true })('+966500000001', d, d), 'unavailable', 'no orders array');
  assertEquals(await mk(200, { orders: [{ order_ref: 'o1', created_at: 'yesterday' }] })('+966500000001', d, d), 'unavailable');
  assertEquals(await mk(500, {})('+966500000001', d, d), 'unavailable');
  assertEquals(await createOrderLister({ url: undefined, token: undefined })('+966500000001', d, d), 'unavailable');
});

Deno.test('attributeBatch: unavailable left for next run; recorded counted; record error logged not thrown', async () => {
  const recorded: [number, SmaOrder[]][] = [];
  const due = [
    { missed_call_id: 1, caller_e164: '+966500000001', window_start: new Date(), window_end: new Date() },
    { missed_call_id: 2, caller_e164: '+966500000002', window_start: new Date(), window_end: new Date() },
    { missed_call_id: 3, caller_e164: '+966500000003', window_start: new Date(), window_end: new Date() },
  ];
  const s = await attributeBatch({
    due: () => Promise.resolve(due),
    listOrders: (p) => Promise.resolve(p.endsWith('2') ? 'unavailable' as const : [{ order_ref: 'o' + p.slice(-1), order_number: null, created_at: new Date().toISOString(), total: 10, status: null }]),
    record: (id, o) => { if (id === 3) return Promise.reject(new Error('db')); recorded.push([id, o]); return Promise.resolve(o.length); },
    log: () => {},
  });
  assertEquals(s, { due: 3, attributed: 1, unavailable: 1, orders: 1 });
  assertEquals(recorded.map((r) => r[0]), [1]);
});
