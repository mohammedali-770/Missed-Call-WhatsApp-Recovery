// yeastar-webhook — receives Yeastar P-Series "Webhook Event Push" requests and
// stores them raw in telephony.pbx_events. verify_jwt = false (config.toml): the
// PBX cannot send a JWT; it is authenticated by X-Signature (see handler.ts).
//
// Writes over a direct Postgres connection (SUPABASE_DB_URL, provided to every
// Edge Function by Supabase) because the telephony schema is deliberately not
// exposed through the Data API. The client is created once per worker and
// reused across warm invocations.
//
// Secrets / env:
//   YEASTAR_WEBHOOK_SECRET            required; the 32-char secret from the PBX
//   YEASTAR_STORE_INVALID_SIGNATURES  optional debug flag, "true" to enable
//   SUPABASE_DB_URL                   provided by Supabase
import postgres from 'npm:postgres@3.4.5';
import { createHandler, type PbxEventRow } from './handler.ts';

let sql: ReturnType<typeof postgres> | null = null;
function db() {
  if (!sql) {
    const url = Deno.env.get('SUPABASE_DB_URL');
    if (!url) throw new Error('SUPABASE_DB_URL missing');
    // prepare:false keeps it compatible with a transaction-mode pooler URL.
    sql = postgres(url, { max: 1, prepare: false, idle_timeout: 20, connect_timeout: 5 });
  }
  return sql;
}

async function insert(row: PbxEventRow): Promise<boolean> {
  const s = db();
  const rows = await s`
    insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
    values (${row.eventType}, ${row.callId}, ${s.json(row.payload as never)}, ${row.signatureValid}, ${row.bodySha256})
    on conflict (body_sha256) do nothing
    returning id`;
  return rows.length > 0;
}

Deno.serve(createHandler({
  secret: Deno.env.get('YEASTAR_WEBHOOK_SECRET'),
  storeInvalid: Deno.env.get('YEASTAR_STORE_INVALID_SIGNATURES') === 'true',
  insert,
}));
