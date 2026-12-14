# Missed-Call WhatsApp Recovery

When a customer calls the Spicy Meal call center (Yeastar P560, queue 6400) and nobody answers, send them an approved WhatsApp template with the ordering link a few minutes later, unless they have been served in the meantime. Everything is logged so missed calls can be measured against orders.

Backend: a **dedicated Supabase project** (not the SMA project). Times are Asia/Riyadh.

## Status

| Phase | What | State |
|---|---|---|
| 0 | Investigation | done |
| 1 | Webhook receiver + raw event capture | **built and tested locally; waiting for the Supabase project** |
| 2 | Missed-call detection | **built and tested on documented fields; queue/wait mapping provisional until real test calls** |
| 3 | Sender (dry run) | **built and tested locally (dry run + concurrency proof); no order source connected yet** |
| 4 | Go live | not started |
| 5 | Reporting | **built and tested locally; 24h callback recovery measured from PBX data; recovered orders show NULL until an order source (Lazywait) is connected** |

## Layout

```
supabase/
  config.toml                                   verify_jwt=false for yeastar-webhook; telephony NOT in [api].schemas
  migrations/20261214090000_telephony_pbx_events.sql
  migrations/20261214100000_telephony_missed_call_detection.sql
  migrations/20261214110000_telephony_sender.sql
  migrations/20261214120000_telephony_cron.sql
  migrations/20261214130000_telephony_reporting.sql
  migrations/20261214140000_telephony_callback_recovery.sql   telephony.calls + 24h callback columns
  tests/missed_call_detection_test.sql          psql -f (runs in a rolled-back transaction)
  tests/sender_test.sql                         psql -f (runs in a rolled-back transaction)
  tests/reporting_test.sql                      psql -f (runs in a rolled-back transaction)
  tests/concurrency/run_concurrency.sh          no-double-send proof (local DB + mock Graph API only)
  functions/
    yeastar-webhook/index.ts                    Deno entrypoint (direct Postgres insert)
    yeastar-webhook/handler.ts                  request handling (tested)
    process-missed-calls/index.ts               sender entrypoint (cron-secret auth, Graph POST, DB)
    process-missed-calls/processor.ts           per-row steps (tested)
    _shared/whatsapp.ts                         template body + response handling (ported from SMA)
    _shared/orderLookup.ts                      order-source client, provider-neutral (no source connected yet)
    _shared/yeastarSignature.ts                 X-Signature verification
    _shared/yeastarEvent.ts                     envelope parsing (event_type, call_id)
    tests/yeastar_webhook_test.ts               deno task test
```

## Webhook security

Per Yeastar's "Monitor Events via Webhook" guide, the PBX signs each request with
`X-Signature = Base64( HMAC-SHA256( raw body, secret ) )`. Only the raw body is signed: no timestamp and no prefix.

- Missing `YEASTAR_WEBHOOK_SECRET` → **503**, nothing stored. The function fails closed.
- Missing or wrong signature → **401**, nothing stored.
- Debug flag `YEASTAR_STORE_INVALID_SIGNATURES=true` (default off) still answers 401, but stores the request with `signature_valid=false`. Use it only if real PBX requests fail verification, to see what was sent. Turn it off afterwards, because while it's on anyone can write rows.
- Idempotency: `body_sha256` is unique. A PBX retry resends the same bytes and is answered 200 without a second row.
- Store failure → **500**, so the PBX retries.

## Missed-call detection (Phase 2)

An AFTER INSERT trigger on `pbx_events` runs `telephony.detect_from_event()`. It writes at most one `telephony.missed_calls` row per `call_id`, for calls that are **inbound, not ANSWERED, and waited at least `min_wait_seconds`**.

| Outcome | `status` | `skip_reason` |
|---|---|---|
| Saudi mobile (normalized to `+9665XXXXXXXX`), configured queue | `pending`, `send_after = called_at + delay_minutes` | |
| Landline, 800/920, short code | `skipped` | `not_saudi_mobile` |
| Foreign number | `skipped` | `not_saudi_number` |
| Withheld / anonymous / empty | `skipped` | `withheld_caller` / `no_caller_id` |
| Extension (6 digits or fewer) | `skipped` | `internal_extension` |
| Queue can't be confirmed from the payload | `skipped` | `queue_unverified` |

Not recorded at all: answered calls, internal and outbound calls, waits under `min_wait_seconds`, and events with an invalid signature.

**Provisional:**
- All Yeastar field knowledge lives in `telephony.extract_call()`. It uses only documented 30012 fields, and 30012 has **no queue number or wait time**.
- A queue matches only when `call_to` is in `settings.queue_numbers`. Anything else is `queue_unverified`, so it is visible but never messaged.
- Wait is `call_duration - talk_duration`.
- `time_start` is read as Asia/Riyadh.
- After the real test calls, only `extract_call()` changes. Then run `select * from telephony.reprocess_events();`. It re-evaluates `skipped` and `pending` rows that were never sent, and never touches anything further along.

If detection throws an error, the raw event is still stored, so the PBX gets a 200 and the error appears as a Postgres WARNING.

`telephony.settings` (single row): `enabled=false`, `dry_run=true`, `delay_minutes=3`, `min_wait_seconds=5`, `cooldown_hours=24`, `template_name`, `template_lang='ar'`, `queue_numbers={6400}`.
`telephony.opt_outs`: numbers that are never messaged (checked at send time, Phase 3).

## Sender (Phase 3)

pg_cron runs `telephony.invoke_processor()` every minute. It POSTs to `process-missed-calls` with header `X-Cron-Secret`, and the function then does the following:

1. **`telephony.claim_due(20)`** locks due `pending` rows (`FOR UPDATE SKIP LOCKED`) and serializes per number with an advisory lock. It re-checks each row at send time:

   | Check, in order | Result |
   |---|---|
   | `settings.enabled = false` | `skipped / disabled` |
   | number in `opt_outs` | `skipped / opted_out` |
   | an ANSWERED call with them after the miss (they called back, or we did) | `cancelled / answered_after_call` |
   | messaged within `cooldown_hours`, or another row for the number is `sending` | `skipped / cooldown` |
   | live and no `template_name` | `skipped / not_configured` |
   | otherwise | `sending` (claim token, `attempts + 1`) |

2. **Order lookup** (when an order source is connected). `ordered` → `cancelled / ordered_after_call`.
3. **Dry run.** If `dry_run` is on, nothing is sent: the exact Graph request is logged and the row becomes `skipped / dry_run`.
4. **Live.**
   - If the order lookup couldn't answer and `order_check_required` is on → `skipped / order_check_unavailable`. It's **off by default**, because no order source exists yet.
   - Otherwise the template is sent and `wamid` is stored.
5. **`telephony.complete_send()`** records the outcome in the append-only `telephony.send_attempts`. A claim completes at most once.

**No double-sends.** WhatsApp has no idempotency key, so the row's state is the guarantee:
- **One claim per attempt.** A row is claimed once per attempt, under lock.
- **Retries only on a definite "not sent".** That means a 429/5xx or a transient Meta error code. Retries happen at most twice, with 2 and 10 minute backoff, then the row is `failed`.
- **Ambiguous outcomes are never retried.** A timeout or a worker that died mid-send ends `failed`, never re-sent.
- **Proven by `tests/concurrency/run_concurrency.sh`.**

**Ordering and the order source.** Customers order at the **Lazywait online store**, `https://order.lazywait.com/store/spicymeal`. That URL is the template's static button, so `template_url_param` stays null.

No order source is connected yet. Lazywait hasn't confirmed an API or webhook that lists orders by customer phone and date, online-store orders included. Until one exists:
- The "ordered after the call" cancel can't run.
- Recovered orders can't be measured.

The contract an adapter has to answer is in `_shared/orderLookup.ts`:
- Request: `POST {phone_e164, since, until?}`.
- Response: `{has_order, orders[]}`.

## Reporting (Phase 5)

**`telephony.v_missed_call_recovery`** gives one row per Riyadh calendar day of the missed call:

| Group | Columns |
|---|---|
| Volume | `missed_calls`, `messages_sent` |
| Skipped | `skipped`, `skipped_by_reason` (jsonb) |
| Cancelled | `cancelled`, `cancelled_answered`, `cancelled_ordered` |
| Other states | `failed`, `in_progress` |
| Recovery | `recovered_orders`, `recovered_customers`, `recovered_order_value`, `recovery_rate` |
| Dry-run baseline | `dry_run_would_send`, `dry_run_orders_2h`, `dry_run_order_value` |
| Callback within 24h (sent) | `callback_called_again_24h`, `callback_reached_24h`, `callback_reached_rate_24h` |
| Callback within 24h (dry run) | `dry_run_called_again_24h`, `dry_run_reached_24h`, `dry_run_reached_rate_24h` |
| Completeness | `attribution_pending`, `callback_window_open` |

**`telephony.v_missed_call_outcomes`** has the same outcomes in long form (`day, status, reason, calls`), for charts.

**What counts as recovered:**
- A non-cancelled order from the same number, at the Lazywait store.
- Placed within **2 hours after the message** (`sent_at`).
- `recovery_rate` is recovered customers ÷ sent messages whose window has been checked.

**Dry-run baseline:** the same measure taken from would-be messages, when nothing was sent. It shows how many people order anyway.

**How orders get in:**
- Orders are in Lazywait, outside this project. Until an order source is connected, `recovered_*` and `dry_run_orders_*` are **NULL (not measured)**, never 0.
- After a message's 2-hour window closes, each `process-missed-calls` run copies that number's orders in the window into the append-only `telephony.recovered_orders`.
- The database enforces the window itself.
- A day's figures are final when `attribution_pending = 0`.

**24h callback recovery** (needs no order source, works from PBX data alone):
- **Called again:** an inbound call from the same number within 24 hours after the message (`sent_at`, or `dry_run_at` for the baseline).
- **Reached:** one of those calls was ANSWERED.
- `callback_reached_rate_24h` = reached ÷ messages whose 24h window has closed. Messages still inside their window are counted in `callback_window_open`, so a day's callback figures are final when it is 0.
- This matches the "called again / reached" recovery in the existing call-center dashboard.
- Every 30012 call (inbound and outbound, answered or not) is kept in **`telephony.calls`**, one row per `call_id`, written by the same `pbx_events` trigger. The send-time "answered after the call" check (`answered_since`) now reads this table instead of scanning raw events. `telephony.reprocess_events()` refreshes it too.
- Provisional: "called again" counts any inbound call from the number. Once the real test calls show the queue field, it may be narrowed to queue 6400.

**Access:** the dashboard reads through the NOLOGIN role `telephony_report_reader`. It can select the two views and nothing else (not `telephony.calls`), and the views expose no phone numbers. The owner creates the login:

```sql
create role call_center_dashboard login password '<strong password>' in role telephony_report_reader;
```

## Deploy (when the new Supabase project exists)

PowerShell or bash, from the repo root:

```bash
supabase link --project-ref <PROJECT_REF>
```

```bash
supabase db push
```

```bash
supabase functions deploy yeastar-webhook
```

Set the secret in **Dashboard → Edge Functions → Secrets**: `YEASTAR_WEBHOOK_SECRET` = the 32-character secret shown in the PBX. The dashboard keeps it out of shell history.

```bash
supabase functions deploy process-missed-calls
```

Edge Function secrets (Dashboard → Edge Functions → Secrets):

| Secret | When |
|---|---|
| `YEASTAR_WEBHOOK_SECRET` | now |
| `PROCESS_MISSED_CALLS_SECRET` | now. Use a long random value, the same one as the Vault secret below. |
| `WHATSAPP_ACCESS_TOKEN`, `WHATSAPP_PHONE_NUMBER_ID` | Phase 4 only. Preferably a separate System User token, not SMA's. |
| `ORDER_LOOKUP_URL`, `ORDER_LOOKUP_TOKEN` | once an order source (Lazywait) is connected |

Vault secrets (Dashboard → Project Settings → Vault), read by the cron job:

| Name | Value |
|---|---|
| `mcwr_project_url` | `https://<PROJECT_REF>.supabase.co` |
| `mcwr_process_secret` | same value as `PROCESS_MISSED_CALLS_SECRET` |

Until both Vault secrets exist, each cron tick does nothing. Nothing is sent while `enabled = false` (the default), and nothing real is sent while `dry_run = true` (also the default). For a dry run, set `enabled = true` and leave `dry_run = true`.

Function URL: `https://<PROJECT_REF>.supabase.co/functions/v1/yeastar-webhook`

## PBX settings (Yeastar P-Series web portal)

**Integrations → API** (API already enabled) → tick **Webhook Event Push** → **Add**:

| Field | Value |
|---|---|
| Webhook URL | `https://<PROJECT_REF>.supabase.co/functions/v1/yeastar-webhook` |
| Secret | generated by the PBX. Copy it into the Supabase secret above. |
| Request Method | **POST** |
| Events | **30012** Call End Details Notification (New CDR), **30039** Call End Timeline Notification, **30011** Call State Changed, **30026** Agent Ringing Timeout |
| Timeout(s) | 5 |
| Retry Count | the highest value offered |

- 30039 needs the **Timeline** feature enabled in the PBX.
- 30011 for trunk calls needs **Call Status Monitor** enabled.
- Four events are only for the test-call phase, so we can see which one identifies queue 6400 abandons. We'll cut down to the ones we need after that.

Then click the **send test** icon. A row with `event_type` null and `payload.event = 'test'` should appear.

## Useful queries

```sql
-- latest captured events
select id, received_at at time zone 'Asia/Riyadh' as riyadh, event_type, call_id, signature_valid
from telephony.pbx_events order by id desc limit 50;

-- everything for one call
select event_type, received_at, jsonb_pretty(payload)
from telephony.pbx_events where call_id = '<call_id>' order by id;
```

## Local tests

```bash
cd supabase/functions
deno task test
```

```bash
psql "$DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/missed_call_detection_test.sql
```

```bash
psql "$DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/sender_test.sql
```

```bash
DB_URL=postgres://postgres@127.0.0.1:54329/mcwr bash supabase/tests/concurrency/run_concurrency.sh
```

Run the SQL tests against a **local or branch database only**. They roll back everything they do.

The concurrency script refuses a non-local `DB_URL`. It writes test rows and sends only to a mock Graph API on 127.0.0.1.
