#!/usr/bin/env bash
# Proves no double-sends under concurrent cron runs. LOCAL ONLY: needs a
# disposable database with the migrations applied (DB_URL), and sends to a mock
# Graph API on 127.0.0.1, never to Meta.
#   DB_URL=postgres://postgres@127.0.0.1:54329/mcwr bash supabase/tests/concurrency/run_concurrency.sh
set -euo pipefail
: "${DB_URL:?set DB_URL to a disposable local database}"
case "$DB_URL" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: DB_URL is not local"; exit 1;; esac
HERE=$(cd "$(dirname "$0")" && pwd); FN="$HERE/../../functions"
P="psql $DB_URL -X -q -v ON_ERROR_STOP=1"
UNIQUE=${UNIQUE:-50}; REPEATS=${REPEATS:-10}; INSTANCES=${INSTANCES:-3}; TICKS=${TICKS:-10}

$P <<SQL
update telephony.settings set enabled = true, dry_run = false, template_name = 'missed_call_ar',
  order_check_required = false, cooldown_hours = 24;
-- UNIQUE numbers, the first REPEATS of them call twice; all due now.
insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
select 30012, 'cc.' || g || '.' || k,
  jsonb_build_object('type', 30012, 'msg', jsonb_build_object('call_id', 'cc.' || g || '.' || k,
    'call_from', '05' || lpad((20000000 + g)::text, 8, '0'), 'call_to', '6400', 'type', 'Inbound',
    'status', 'ABANDONED', 'call_duration', 30, 'talk_duration', 0,
    'time_start', to_char((now() - interval '20 minutes' + k * interval '1 minute') at time zone 'Asia/Riyadh', 'YYYY-MM-DD HH24:MI:SS'))),
  true, encode(sha256(convert_to('cc.' || g || '.' || k, 'UTF8')), 'hex')
from generate_series(1, $UNIQUE) g, generate_series(1, 2) k
where k = 1 or g <= $REPEATS;
SQL
echo "due pending rows: $($P -tAc "select count(*) from telephony.missed_calls where status = 'pending' and call_id like 'cc.%'")"

pids=()
MOCK_PORT=8099 deno run --allow-net --allow-env "$HERE/mock_graph.ts" >/dev/null 2>&1 & pids+=($!)
for i in $(seq 1 "$INSTANCES"); do
  DENO_SERVE_ADDRESS="tcp:127.0.0.1:$((8010 + i))" SUPABASE_DB_URL="$DB_URL" PROCESS_MISSED_CALLS_SECRET=cc \
  WHATSAPP_ACCESS_TOKEN=fake WHATSAPP_PHONE_NUMBER_ID=123 WHATSAPP_GRAPH_BASE=http://127.0.0.1:8099 \
    deno run --allow-net --allow-env --allow-read --allow-sys "$FN/process-missed-calls/index.ts" >/dev/null 2>&1 & pids+=($!)
done
trap 'kill ${pids[@]} 2>/dev/null' EXIT
sleep 6

echo "firing $((INSTANCES * TICKS)) concurrent ticks across $INSTANCES instances..."
ticks=()
for t in $(seq 1 "$TICKS"); do for i in $(seq 1 "$INSTANCES"); do
  curl -s -X POST "127.0.0.1:$((8010 + i))" -H 'X-Cron-Secret: cc' -o /dev/null & ticks+=($!)
done; done
wait "${ticks[@]}"
sleep 1

RECEIVED=$(curl -s 127.0.0.1:8099/_received)
$P -v unique="$UNIQUE" -v received="$RECEIVED" <<'SQL'
\pset footer off
create temp table recv as
  select r->>'to' as to_num, r->>'wamid' as wamid from jsonb_array_elements(:'received'::jsonb) r;
select set_config('cc.unique', :'unique', false) \g /dev/null
\echo '== outcome per row =='
select status, skip_reason, count(*) from telephony.missed_calls where call_id like 'cc.%' group by 1, 2 order by 1, 2;
\echo '== checks =='
select
  (select count(*) from recv)                                              as requests_to_meta,
  (select count(distinct to_num) from recv)                                as distinct_numbers_messaged,
  (select count(*) from (select to_num from recv group by 1 having count(*) > 1) d) as numbers_messaged_twice,
  (select count(*) from telephony.missed_calls where call_id like 'cc.%' and status = 'sent') as rows_sent,
  (select count(*) from telephony.send_attempts a join telephony.missed_calls m on m.id = a.missed_call_id
     where m.call_id like 'cc.%' and a.outcome = 'sent')                   as sent_attempt_rows,
  (select count(*) from telephony.missed_calls m join recv on recv.wamid = m.wa_message_id
     where m.call_id like 'cc.%' and '+' || recv.to_num = m.caller_e164)   as wamids_matching_mock;
do $$ begin
  assert (select count(*) from (select to_num from recv group by 1 having count(*) > 1) d) = 0, 'a number was messaged twice';
  assert (select count(*) from recv) = current_setting('cc.unique')::int, 'expected exactly one message per distinct number';
  assert (select count(*) from telephony.missed_calls where call_id like 'cc.%' and status in ('pending', 'sending')) = 0, 'work left over';
  assert (select count(*) from telephony.missed_calls where call_id like 'cc.%' and status = 'sent') = current_setting('cc.unique')::int;
end $$;
\echo '== NO DOUBLE-SENDS: PASSED =='
SQL
