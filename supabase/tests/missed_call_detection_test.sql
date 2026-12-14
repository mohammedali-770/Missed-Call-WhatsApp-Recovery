-- Phase 2 detection tests. Run: psql -v ON_ERROR_STOP=1 -f supabase/tests/missed_call_detection_test.sql
-- Fixtures are shaped from the DOCUMENTED 30012 fields only (not real captures);
-- they are replaced/extended with the real test-call payloads after Phase 1 step 5.
-- Everything runs in one transaction and is rolled back.
\set QUIET on
begin;

-- helper: insert a signed event as the webhook would
create function pg_temp.ev(p jsonb, p_valid boolean default true) returns bigint
language sql as $$
  insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
  values ((p->>'type')::int, p->'msg'->>'call_id', p, p_valid, encode(sha256(convert_to(p::text || random()::text, 'UTF8')), 'hex'))
  returning id $$;

create function pg_temp.cdr(call_id text, caller text, status text, typ text,
                            call_to text default '6400', dur int default 30, talk int default 0,
                            t text default '2026-12-14 13:05:00') returns jsonb
language sql as $$
  select jsonb_build_object('type', 30012, 'sn', 'TEST', 'msg', jsonb_build_object(
    'call_id', call_id, 'time_start', t, 'call_from', caller, 'call_to', call_to,
    'call_duration', dur, 'talk_duration', talk, 'status', status, 'type', typ,
    'did_number', '920031495', 'agent_ring_time', 0, 'uid', 'u-' || call_id)) $$;

-- ---- classify_caller ------------------------------------------------------
do $$
declare r record;
begin
  for r in select * from (values
    ('0501234567',      '+966501234567', null),
    ('501234567',       '+966501234567', null),
    ('966501234567',    '+966501234567', null),
    ('+966 50 123 4567','+966501234567', null),
    ('00966501234567',  '+966501234567', null),
    ('+9660501234567',  '+966501234567', null),
    ('٠٥٠١٢٣٤٥٦٧',      '+966501234567', null),
    ('0112345678',      null, 'not_saudi_mobile'),
    ('920031495',       null, 'not_saudi_mobile'),
    ('+971501234567',   null, 'not_saudi_number'),
    ('anonymous',       null, 'withheld_caller'),
    ('0000',            null, 'withheld_caller'),
    ('',                null, 'no_caller_id'),
    (null,              null, 'no_caller_id'),
    ('1002',            null, 'internal_extension'),
    ('6400',            null, 'internal_extension'),
    ('50+1234567',      null, 'invalid_number')
  ) v(raw, e164, reason) loop
    assert (select row(c.e164, c.skip_reason) is not distinct from row(r.e164, r.reason) from telephony.classify_caller(r.raw) c),
      format('classify_caller(%L) = %s', r.raw, (select row(c.e164, c.skip_reason) from telephony.classify_caller(r.raw) c));
  end loop;
end $$;

\o /dev/null
-- ---- the four test-call types (documented-field versions) -----------------
select pg_temp.ev(pg_temp.cdr('a.answered', '0501111111', 'ANSWERED', 'Inbound', talk => 40));       -- (a)
select pg_temp.ev(pg_temp.cdr('b.abandoned', '0502222222', 'ABANDONED', 'Inbound', dur => 25));      -- (b)
select pg_temp.ev(pg_temp.cdr('c.after_hours', '0503333333', 'NO ANSWER', 'Inbound',
                              call_to => '920031495', dur => 12, t => '2026-12-14 04:10:00'));        -- (c)
select pg_temp.ev(pg_temp.cdr('d.internal', '1002', 'NO ANSWER', 'Internal', call_to => '1000'));     -- (d)
-- edge cases
select pg_temp.ev(pg_temp.cdr('e.short', '0504444444', 'ABANDONED', 'Inbound', dur => 3));           -- < min_wait
select pg_temp.ev(pg_temp.cdr('f.landline', '0112345678', 'ABANDONED', 'Inbound'));
select pg_temp.ev(pg_temp.cdr('g.anon', 'anonymous', 'ABANDONED', 'Inbound'));
select pg_temp.ev(pg_temp.cdr('h.unsigned', '0505555555', 'ABANDONED', 'Inbound'), false);           -- bad signature
select pg_temp.ev(pg_temp.cdr('i.voicemail', '0506666666', 'VOICEMAIL', 'inbound'));
select pg_temp.ev(pg_temp.cdr('b.abandoned', '0502222222', 'ABANDONED', 'Inbound', dur => 25));      -- duplicate CDR
select pg_temp.ev(pg_temp.cdr('j.outbound', '1002', 'NO ANSWER', 'Outbound', call_to => '0507777777'));
select pg_temp.ev('{"event":"test","message":"This is a webhook connectivity test."}'::jsonb);

\o
\echo
\echo '== detection results (fixtures) =='
\pset footer off
select call_id, caller_raw, caller_e164, wait_seconds, status, skip_reason,
       to_char(called_at at time zone 'Asia/Riyadh', 'HH24:MI') as called_riyadh,
       to_char(send_after at time zone 'Asia/Riyadh', 'HH24:MI') as send_after_riyadh
from telephony.missed_calls order by call_id;

do $$
declare n int;
begin
  assert not exists (select 1 from telephony.missed_calls where call_id in
    ('a.answered', 'd.internal', 'e.short', 'h.unsigned', 'j.outbound')), 'non-missed calls must not be recorded';
  select count(*) into n from telephony.missed_calls where call_id = 'b.abandoned';
  assert n = 1, 'duplicate CDR must not create a second row';
  assert (select status = 'pending' and caller_e164 = '+966502222222' and wait_seconds = 25
            and send_after = called_at + interval '3 minutes'
            and called_at = timestamptz '2026-12-14 13:05:00+03'
          from telephony.missed_calls where call_id = 'b.abandoned'), 'abandoned queue call -> pending';
  assert (select status = 'skipped' and skip_reason = 'queue_unverified'
          from telephony.missed_calls where call_id = 'c.after_hours'), 'call_to not a queue -> queue_unverified';
  assert (select skip_reason = 'not_saudi_mobile' from telephony.missed_calls where call_id = 'f.landline');
  assert (select skip_reason = 'withheld_caller' from telephony.missed_calls where call_id = 'g.anon');
  assert (select status = 'pending' from telephony.missed_calls where call_id = 'i.voicemail'), 'voicemail counts as missed';
end $$;

-- ---- reprocess: settings change re-evaluates unsent rows only --------------
update telephony.settings set queue_numbers = '{6400,920031495}';
update telephony.missed_calls set status = 'sent', sent_at = now(), wa_message_id = 'wamid.TEST'
  where call_id = 'b.abandoned';
\echo '== reprocess_events() after adding 920031495 to queue_numbers =='
select * from telephony.reprocess_events();
do $$
begin
  assert (select status = 'pending' and skip_reason is null from telephony.missed_calls where call_id = 'c.after_hours'),
    'reprocess must re-evaluate a skipped row';
  assert (select status = 'sent' and wa_message_id = 'wamid.TEST' from telephony.missed_calls where call_id = 'b.abandoned'),
    'reprocess must never touch a sent row';
end $$;

-- ---- detection failure never blocks ingestion ------------------------------
alter table telephony.missed_calls add constraint t_force_fail check (call_id <> 'k.fail');
\o /dev/null
select pg_temp.ev(pg_temp.cdr('k.fail', '0508888888', 'ABANDONED', 'Inbound'));
\o
do $$
begin
  assert exists (select 1 from telephony.pbx_events where call_id = 'k.fail'), 'raw event kept even if detection fails';
  assert not exists (select 1 from telephony.missed_calls where call_id = 'k.fail');
end $$;

-- ---- access model ----------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['settings', 'opt_outs', 'missed_calls'] loop
    assert (select relrowsecurity from pg_class where oid = ('telephony.' || t)::regclass), t || ' RLS';
    assert not has_table_privilege('anon', 'telephony.' || t, 'select'), t || ' anon select';
    assert not has_table_privilege('authenticated', 'telephony.' || t, 'select'), t || ' authenticated select';
  end loop;
  assert not has_function_privilege('anon', 'telephony.reprocess_events(timestamptz)', 'execute');
  assert not has_function_privilege('authenticated', 'telephony.detect_from_event(bigint, boolean)', 'execute');
  assert (select count(*) = 1 from telephony.settings), 'single settings row';
end $$;
do $$ begin
  insert into telephony.settings (id) values (false);
  raise exception 'second settings row was allowed';
exception when check_violation then null;
end $$;

\echo '== ALL PHASE 2 ASSERTIONS PASSED =='
rollback;
