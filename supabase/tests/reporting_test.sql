-- Phase 5 reporting tests. psql -v ON_ERROR_STOP=1 -f supabase/tests/reporting_test.sql
-- Synthetic rows (not real data). One transaction, rolled back.
\set QUIET on
\o /dev/null
begin;

insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
values (1, null, '{}', true, repeat('f', 64));

-- Riyadh 2026-12-10: a 23:50 call is still the 10th; 00:10 on the 11th is the 11th
-- (UTC 20:50 vs 21:10 on the 10th).
create function pg_temp.mc(call_id text, phone text, called timestamptz, status text,
                           reason text default null, sent timestamptz default null, dry timestamptz default null)
returns bigint language sql as $$
  insert into telephony.missed_calls (call_id, source_event_id, caller_e164, called_at, status, skip_reason,
                                      wa_message_id, sent_at, dry_run_at, attempts)
  values (call_id, (select max(id) from telephony.pbx_events), phone, called, status, reason,
          case when status = 'sent' then 'wamid.' || call_id end, sent, dry,
          case when status in ('sent', 'failed') or reason = 'dry_run' then 1 else 0 end)
  returning id $$;

select pg_temp.mc('r.sent1',  '+966500000001', '2026-12-10 13:00+03', 'sent', null, '2026-12-10 13:03+03') as sent1 \gset
select pg_temp.mc('r.sent2',  '+966500000002', '2026-12-10 23:50+03', 'sent', null, '2026-12-10 23:53+03') as sent2 \gset
select pg_temp.mc('r.sent3',  '+966500000003', '2026-12-11 00:10+03', 'sent', null, '2026-12-11 00:13+03') as sent3 \gset
select pg_temp.mc('r.dry1',   '+966500000004', '2026-12-10 14:00+03', 'skipped', 'dry_run', null, '2026-12-10 14:03+03') as dry1 \gset
select pg_temp.mc('r.cool',   '+966500000001', '2026-12-10 15:00+03', 'skipped', 'cooldown');
select pg_temp.mc('r.land',   null,            '2026-12-10 15:30+03', 'skipped', 'not_saudi_mobile');
select pg_temp.mc('r.ans',    '+966500000005', '2026-12-10 16:00+03', 'cancelled', 'answered_after_call');
select pg_temp.mc('r.ord',    '+966500000006', '2026-12-10 16:30+03', 'cancelled', 'ordered_after_call');
select pg_temp.mc('r.fail',   '+966500000007', '2026-12-10 17:00+03', 'failed');

-- sent1: one order in the window, one 2h01m after (outside), one before the message, one cancelled
select telephony.record_attribution(:sent1, '[
  {"order_ref":"o1","order_number":"SM-1","created_at":"2026-12-10T13:40:00+03:00","total":52.50,"status":"delivered"},
  {"order_ref":"o2","order_number":"SM-2","created_at":"2026-12-10T15:04:00+03:00","total":99.00,"status":"delivered"},
  {"order_ref":"o3","order_number":"SM-3","created_at":"2026-12-10T13:01:00+03:00","total":10.00,"status":"delivered"},
  {"order_ref":"o4","order_number":"SM-4","created_at":"2026-12-10T14:00:00+03:00","total":30.00,"status":"cancelled"}
]'::jsonb) as n1 \gset
-- repeated call: no duplicates
select telephony.record_attribution(:sent1, '[
  {"order_ref":"o1","order_number":"SM-1","created_at":"2026-12-10T13:40:00+03:00","total":52.50,"status":"delivered"}
]'::jsonb) as n1b \gset
-- sent2: two orders in the window
select telephony.record_attribution(:sent2, '[
  {"order_ref":"o5","created_at":"2026-12-11T00:20:00+03:00","total":40,"status":"received"},
  {"order_ref":"o6","created_at":"2026-12-11T01:50:00+03:00","total":25.25,"status":"received"}
]'::jsonb);
-- sent3: lookup answered, no orders
select telephony.record_attribution(:sent3, '[]'::jsonb);
-- dry1: an order arrived anyway (baseline)
select telephony.record_attribution(:dry1, '[
  {"order_ref":"o7","created_at":"2026-12-10T15:00:00+03:00","total":70,"status":"delivered"}
]'::jsonb);

-- 24h callback recovery fixtures: CDRs through the real trigger (-> telephony.calls)
create function pg_temp.cdr(call_id text, caller text, riyadh text, status text, dur int default 40) returns void
language sql as $$
  insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
  values (30012, call_id, jsonb_build_object('type', 30012, 'msg', jsonb_build_object(
      'call_id', call_id, 'type', 'Inbound', 'status', status, 'call_from', caller, 'call_to', '6400',
      'call_duration', dur, 'talk_duration', case when status = 'ANSWERED' then 30 else 0 end,
      'time_start', riyadh)),
    true, encode(sha256(convert_to(call_id, 'UTF8')), 'hex')) $$;
select pg_temp.cdr('cb.before',  '0500000001', '2026-12-10 13:01:00', 'ANSWERED');   -- before sent1's message: ignored
select pg_temp.cdr('cb.1',       '0500000001', '2026-12-10 20:00:00', 'ANSWERED');   -- sent1: called again + reached
select pg_temp.cdr('cb.2',       '0500000002', '2026-12-11 10:00:00', 'ABANDONED', 3); -- sent2: called again (3s hang-up: no new missed row), not reached
select pg_temp.cdr('cb.3.late',  '0500000003', '2026-12-12 01:00:00', 'ANSWERED');   -- sent3: after 24h, ignored
select pg_temp.cdr('cb.dry',     '0500000004', '2026-12-10 18:00:00', 'ANSWERED');   -- dry-run baseline: reached

\o
\echo '== v_missed_call_recovery =='
\pset footer off
select * from telephony.v_missed_call_recovery order by day;
\echo '== v_missed_call_outcomes =='
select * from telephony.v_missed_call_outcomes order by day, status, reason;
\o /dev/null

do $$
declare d10 record; d11 record;
begin
  select * into d10 from telephony.v_missed_call_recovery where day = '2026-12-10';
  select * into d11 from telephony.v_missed_call_recovery where day = '2026-12-11';
  assert d10.missed_calls = 8, 'day 10: 8 calls (23:50 Riyadh stays on the 10th)';
  assert d11.missed_calls = 1, 'day 11: the 00:10 Riyadh call';
  assert d10.messages_sent = 2 and d11.messages_sent = 1;
  assert d10.skipped = 3 and d10.skipped_by_reason = '{"cooldown":1,"dry_run":1,"not_saudi_mobile":1}'::jsonb,
    d10.skipped_by_reason::text;
  assert d10.cancelled = 2 and d10.cancelled_answered = 1 and d10.cancelled_ordered = 1;
  assert d10.failed = 1;
  -- sent1: only o1 counts (o2 outside 2h, o3 before message, o4 cancelled); sent2: o5 + o6
  assert d10.recovered_orders = 3, 'recovered orders ' || d10.recovered_orders;
  assert d10.recovered_customers = 2;
  assert d10.recovered_order_value = 117.75, 'value ' || d10.recovered_order_value;
  assert d10.recovery_rate = 1.0000;
  assert d11.recovered_orders = 0 and d11.recovery_rate = 0;
  assert d10.dry_run_would_send = 1 and d10.dry_run_orders_2h = 1 and d10.dry_run_order_value = 70;
  assert d10.attribution_pending = 0;
end $$;

do $$ begin
  assert (select count(*) from telephony.recovered_orders) = 5, 'o1, o4(stored, cancelled), o5, o6, o7';
  assert not exists (select 1 from telephony.recovered_orders where order_ref in ('o2', 'o3')), 'window enforced in DB';
end $$;

do $$
declare d10 record; d11 record;
begin
  select * into d10 from telephony.v_missed_call_recovery where day = '2026-12-10';
  select * into d11 from telephony.v_missed_call_recovery where day = '2026-12-11';
  assert (select count(*) from telephony.calls where call_id like 'cb.%') = 5, 'calls table filled by the trigger';
  assert d10.callback_called_again_24h = 2 and d10.callback_reached_24h = 1 and d10.callback_reached_rate_24h = 0.5000,
    format('day 10 callbacks %s/%s/%s', d10.callback_called_again_24h, d10.callback_reached_24h, d10.callback_reached_rate_24h);
  assert d11.callback_called_again_24h = 0 and d11.callback_reached_rate_24h = 0, 'call after 24h not counted';
  assert d10.dry_run_called_again_24h = 1 and d10.dry_run_reached_24h = 1 and d10.dry_run_reached_rate_24h = 1.0000;
  assert d10.callback_window_open = 0;
  -- the send-time check reads telephony.calls too
  assert telephony.answered_since('+966500000001', '2026-12-10 13:03+03');
  assert not telephony.answered_since('+966500000002', '2026-12-10 23:53+03'), 'abandoned callback is not answered';
end $$;

-- a day whose messages were never attributed reports NULL (unknown), not 0
select pg_temp.mc('r.unmeasured', '+966500000010', '2026-12-12 13:00+03', 'sent', null, '2026-12-12 13:03+03');
do $$ begin
  assert (select recovered_orders is null and recovered_customers is null and recovered_order_value is null
                 and recovery_rate is null and attribution_pending = 1 and messages_sent = 1
          from telephony.v_missed_call_recovery where day = '2026-12-12'), 'unmeasured day must be NULL, not 0';
end $$;

-- attribution_due: only closed windows that were not fetched
select pg_temp.mc('r.recent', '+966500000008', now() - interval '1 hour', 'sent', null, now() - interval '55 minutes');
select pg_temp.mc('r.old',    '+966500000009', now() - interval '5 hours', 'sent', null, now() - interval '4 hours') as old \gset
do $$ begin
  assert (select array_agg(missed_call_id order by missed_call_id) from telephony.attribution_due(50))
         = (select array_agg(id order by id) from telephony.missed_calls where call_id in ('r.old', 'r.unmeasured')),
         'only closed, unfetched windows are due';
  assert (select sum(callback_window_open) from telephony.v_missed_call_recovery) >= 1, 'recent message: window open';
  assert (select attribution_pending from telephony.v_missed_call_recovery
          where day = (now() at time zone 'Asia/Riyadh')::date
             or day = ((now() - interval '5 hours') at time zone 'Asia/Riyadh')::date
          order by day desc limit 1) >= 1;
end $$;

-- access: the reader role sees the aggregates, never the rows behind them
set role telephony_report_reader;
do $$ begin
  perform * from telephony.v_missed_call_recovery;
  perform * from telephony.v_missed_call_outcomes;
  begin
    perform * from telephony.missed_calls;
    raise exception 'reader could read missed_calls';
  exception when insufficient_privilege then null;
  end;
  begin
    perform * from telephony.recovered_orders;
    raise exception 'reader could read recovered_orders';
  exception when insufficient_privilege then null;
  end;
  begin
    perform * from telephony.calls;
    raise exception 'reader could read calls';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;
do $$ begin
  assert not has_table_privilege('anon', 'telephony.v_missed_call_recovery', 'select');
  assert not has_table_privilege('authenticated', 'telephony.v_missed_call_recovery', 'select');
  assert not has_function_privilege('anon', 'telephony.record_attribution(bigint, jsonb)', 'execute');
end $$;
do $$ begin
  delete from telephony.recovered_orders;
  raise exception 'recovered_orders delete allowed';
exception when insufficient_privilege then null;
end $$;

\o
\echo '== ALL PHASE 5 ASSERTIONS PASSED =='
rollback;
