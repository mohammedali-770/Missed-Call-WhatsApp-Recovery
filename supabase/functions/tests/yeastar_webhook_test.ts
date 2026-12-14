import { assert, assertEquals } from 'jsr:@std/assert@1';
import { sha256Hex, verifyYeastarSignature, yeastarSignature } from '../_shared/yeastarSignature.ts';
import { parseYeastarEvent } from '../_shared/yeastarEvent.ts';
import { createHandler, MAX_BODY_BYTES, type PbxEventRow } from '../yeastar-webhook/handler.ts';

const SECRET = 'abcdefghijklmnopqrstuvwxyz012345'; // 32 chars, test-only
const enc = new TextEncoder();

// Shaped like the 30012 example in the Yeastar docs (values are the doc's).
const CDR_BODY = JSON.stringify({
  type: 30012, sn: '3631A2124XXX',
  msg: {
    call_id: '1780625997.105', time_start: '2026-06-05 10:19:57', call_from: '1002', call_to: '1000',
    call_duration: 15, talk_duration: 10, src_trunk_name: '', dst_trunk_name: '', pin_code: '',
    status: 'ANSWERED', type: 'Internal', recording: '', recording_path: '', did_number: '', did_name: '',
    agent_ring_time: 0, uid: '202606051019574F506', call_note_id: '20260605101957-AACE5', enb_call_note: 2, is_display: 1,
  },
});

/** Independent reference: openssl dgst -sha256 -hmac <secret> -binary | base64 */
async function opensslSignature(body: string, secret: string): Promise<string> {
  const p = new Deno.Command('openssl', {
    args: ['dgst', '-sha256', '-hmac', secret, '-binary'], stdin: 'piped', stdout: 'piped',
  }).spawn();
  const w = p.stdin.getWriter(); await w.write(enc.encode(body)); await w.close();
  const out = await p.output();
  let bin = ''; for (const b of out.stdout) bin += String.fromCharCode(b);
  return btoa(bin);
}

function memoryStore() {
  const rows = new Map<string, PbxEventRow>();
  return {
    rows,
    insert: (r: PbxEventRow) => {
      if (rows.has(r.bodySha256)) return Promise.resolve(false);
      rows.set(r.bodySha256, r); return Promise.resolve(true);
    },
  };
}

const post = (body: string, sig?: string, headers: Record<string, string> = {}) =>
  new Request('http://local/yeastar-webhook', {
    method: 'POST', body,
    headers: { 'Content-Type': 'application/json', ...(sig !== undefined ? { 'X-Signature': sig } : {}), ...headers },
  });

const quiet = () => {};

// --- signature ---------------------------------------------------------------

Deno.test('signature matches openssl (Base64 HMAC-SHA256 of raw body)', async () => {
  for (const body of [CDR_BODY, '{}', '{"a":"عربي ✓"}', '']) {
    assertEquals(await yeastarSignature(enc.encode(body), SECRET), await opensslSignature(body, SECRET));
  }
});

Deno.test('verify: valid passes; tampered body, wrong secret, hex/prefixed/empty header fail', async () => {
  const body = enc.encode(CDR_BODY);
  const sig = await yeastarSignature(body, SECRET);
  assert(await verifyYeastarSignature(body, sig, SECRET));
  assert(await verifyYeastarSignature(body, ` ${sig} `, SECRET), 'surrounding whitespace tolerated');
  assert(!await verifyYeastarSignature(enc.encode(CDR_BODY.replace('ANSWERED', 'NO ANSWER')), sig, SECRET));
  assert(!await verifyYeastarSignature(enc.encode(CDR_BODY + ' '), sig, SECRET), 'one extra byte');
  assert(!await verifyYeastarSignature(body, sig, SECRET.replace('a', 'b')));
  assert(!await verifyYeastarSignature(body, 'sha256=' + sig, SECRET));
  const hex = Array.from(atob(sig), (c) => c.charCodeAt(0).toString(16).padStart(2, '0')).join('');
  assert(!await verifyYeastarSignature(body, hex, SECRET), 'hex is not the documented encoding');
  assert(!await verifyYeastarSignature(body, '', SECRET));
  assert(!await verifyYeastarSignature(body, null, SECRET));
  assert(!await verifyYeastarSignature(body, sig, ''));
});

// --- parsing -----------------------------------------------------------------

Deno.test('parse: 30012 object msg, 30011 string msg, test ping, non-JSON', () => {
  const cdr = parseYeastarEvent(CDR_BODY);
  assertEquals([cdr.eventType, cdr.callId], [30012, '1780625997.105']);

  const s = parseYeastarEvent(JSON.stringify({ type: 30011, sn: 'X', msg: JSON.stringify({ call_id: '17.5', members: [] }) }));
  assertEquals([s.eventType, s.callId], [30011, '17.5']);

  const t = parseYeastarEvent('{"event": "test", "message": "This is a webhook connectivity test."}');
  assertEquals([t.eventType, t.callId], [null, null]);

  const junk = parseYeastarEvent('not json');
  assertEquals(junk.payload, { _unparsed: 'not json' });
  assertEquals(junk.eventType, null);

  assertEquals(parseYeastarEvent('{"type":"30026","msg":{"call_id":1713151497.32}}').eventType, 30026);
});

// --- handler -----------------------------------------------------------------

Deno.test('handler: valid request stored once, retry is a 200 duplicate', async () => {
  const store = memoryStore();
  const h = createHandler({ secret: SECRET, storeInvalid: false, insert: store.insert, log: quiet });
  const sig = await yeastarSignature(enc.encode(CDR_BODY), SECRET);

  const r1 = await h(post(CDR_BODY, sig));
  assertEquals(r1.status, 200);
  assertEquals(await r1.json(), { status: 'ok', duplicate: false });
  const r2 = await h(post(CDR_BODY, sig));
  assertEquals(await r2.json(), { status: 'ok', duplicate: true });

  assertEquals(store.rows.size, 1);
  const row = [...store.rows.values()][0];
  assertEquals([row.eventType, row.callId, row.signatureValid], [30012, '1780625997.105', true]);
  assertEquals(row.bodySha256, await sha256Hex(enc.encode(CDR_BODY)));
});

Deno.test('handler: tampered body -> 401 and nothing stored', async () => {
  const store = memoryStore();
  const h = createHandler({ secret: SECRET, storeInvalid: false, insert: store.insert, log: quiet });
  const sig = await yeastarSignature(enc.encode(CDR_BODY), SECRET);
  const res = await h(post(CDR_BODY.replace('"ANSWERED"', '"ABANDONED"'), sig));
  assertEquals(res.status, 401);
  assertEquals((await h(post(CDR_BODY))).status, 401, 'missing header');
  assertEquals(store.rows.size, 0);
});

Deno.test('handler: debug flag stores a bad-signature request as signature_valid=false, still 401', async () => {
  const store = memoryStore();
  const h = createHandler({ secret: SECRET, storeInvalid: true, insert: store.insert, log: quiet });
  const res = await h(post(CDR_BODY, 'bogus'));
  assertEquals(res.status, 401);
  assertEquals([...store.rows.values()][0].signatureValid, false);
});

Deno.test('handler: missing secret 503, GET 405, oversized 413, store error 500', async () => {
  const store = memoryStore();
  assertEquals((await createHandler({ secret: '', storeInvalid: false, insert: store.insert, log: quiet })(post('{}', 'x'))).status, 503);
  const h = createHandler({ secret: SECRET, storeInvalid: false, insert: store.insert, log: quiet });
  assertEquals((await h(new Request('http://local/', { method: 'GET' }))).status, 405);
  assertEquals((await h(post('x'.repeat(MAX_BODY_BYTES + 1), 'x'))).status, 413);
  const failing = createHandler({ secret: SECRET, storeInvalid: false, insert: () => Promise.reject(new Error('db down')), log: quiet });
  assertEquals((await failing(post(CDR_BODY, await yeastarSignature(enc.encode(CDR_BODY), SECRET)))).status, 500);
  assertEquals(store.rows.size, 0);
});
