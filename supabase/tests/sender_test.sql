-- Phase 3 sender state-machine tests. psql -v ON_ERROR_STOP=1 -f supabase/tests/sender_test.sql
-- Documented-field fixtures (not real captures). One transaction, rolled back.
-- Note: now() is constant inside a transaction, so "time passing" is simulated by
-- moving timestamps on rows.
\set QUIET on
\o /dev/null
begin;

create function pg_temp.missed(call_id text, caller text, mins_ago int default 10) returns bigint
language plpgsql as $$
declare v bigint;
begin
  insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
  values (30012, call_id, jsonb_build_object('type', 30012, 'sn', 'TEST', 'msg', jsonb_build_object(
      'call_id', call_id, 'call_from', caller, 'call_to', '6400', 'type', 'Inbound', 'status', 'ABANDONED',
      'call_duration', 30, 'talk_duration', 0,
      'time_start', to_char((now() - make_interval(mins => mins_ago)) at time zone 'Asia/Riyadh', 'YYYY-MM-DD HH24:MI:SS'))),
    true, encode(sha256(convert_to(call_id || random()::text, 'UTF8')), 'hex'));
  select id into v from telephony.missed_calls m where m.call_id = missed.call_id;
  return v;
end $$;

-- an ANSWERED CDR involving `party` that started `mins_ago` minutes ago
create function pg_temp.answered(call_id text, direction text, party text, mins_ago int) returns void
language sql as $$
  insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
  values (30012, call_id, jsonb_build_object('type', 30012, 'msg', jsonb_build_object(
      'call_id', call_id, 'type', direction, 'status', 'ANSWERED', 'call_duration', 60, 'talk_duration', 50,
      'call_from', case when direction = 'Inbound' then party else '1002' end,
      'call_to',   case when direction = 'Inbound' then '6400' else party end,
      'time_start', to_char((now() - make_interval(mins => mins_ago)) at time zone 'Asia/Riyadh', 'YYYY-MM-DD HH24:MI:SS'))),
    true, encode(sha256(convert_to(call_id || random()::text, 'UTF8')), 'hex')) $$;

create function pg_temp.st(p_call text) returns text language sql as $$
  select status || coalesce('/' || skip_reason, '') from telephony.missed_calls where call_id = p_call $$;

-- ---- 1. enabled = false ----------------------------------------------------
select pg_temp.missed('s.disabled', '0501000001') \gset
do $$ begin
  assert (select count(*) from telephony.claim_due(50)) = 0, 'nothing claimed while disabled';
  assert pg_temp.st('s.disabled') = 'skipped/disabled', pg_temp.st('s.disabled');
end $$;

update telephony.settings set enabled = true;   -- dry_run stays true

-- ---- 2. re-checks at send time --------------------------------------------
select pg_temp.missed('s.optout',   '0501000002');
insert into telephony.opt_outs values ('+966501000002');
select pg_temp.missed('s.answered', '0501000003', 10);
select pg_temp.answered('s.answered.later', 'Inbound', '0501000003', 5);      -- they called back and got through
select pg_temp.missed('s.callback', '0501000004', 10);
select pg_temp.answered('s.callback.out', 'Outbound', '0501000004', 4);       -- an agent called them back
select pg_temp.missed('s.earlier_answer', '0501000005', 10);
select pg_temp.answered('s.earlier.ans', 'Inbound', '0501000005', 30);       -- answered BEFORE the miss: no cancel
select pg_temp.missed('s.dup1', '0501000006', 12);
select pg_temp.missed('s.dup2', '0501000006', 11);                           -- same number, 1 min later
select pg_temp.missed('s.future', '0501000007', 1);                          -- send_after (+3 min) not reached
select pg_temp.missed('s.prior', '0501000008', 10);
-- that number was really messaged 2 hours ago
insert into telephony.pbx_events (event_type, call_id, payload, signature_valid, body_sha256)
  values (1, null, '{}', true, repeat('e', 64));
insert into telephony.missed_calls (call_id, source_event_id, caller_e164, called_at, status, wa_message_id, sent_at)
  select 's.prior.sent', max(id), '+966501000008', now() - interval '3 hours', 'sent', 'wamid.OLD', now() - interval '2 hours'
  from telephony.pbx_events;

create temp table claimed as select * from telephony.claim_due(50);

\echo '== claim_due (dry run) =='
\o
select c.missed_call_id, m.call_id, c.attempt_no, c.dry_run from claimed c join telephony.missed_calls m on m.id = c.missed_call_id order by 1;
\o /dev/null

do $$ begin
  assert pg_temp.st('s.optout')   = 'skipped/opted_out', pg_temp.st('s.optout');
  assert pg_temp.st('s.answered') = 'cancelled/answered_after_call', pg_temp.st('s.answered');
  assert pg_temp.st('s.callback') = 'cancelled/answered_after_call', pg_temp.st('s.callback');
  assert pg_temp.st('s.earlier_answer') = 'sending', pg_temp.st('s.earlier_answer');
  assert pg_temp.st('s.dup1') = 'sending' and pg_temp.st('s.dup2') = 'skipped/cooldown', 'second call from same number -> cooldown';
  assert pg_temp.st('s.future') = 'pending', 'not due yet';
  assert pg_temp.st('s.prior') = 'skipped/cooldown', 'messaged 2h ago -> cooldown';
  assert (select count(*) from claimed) = 2;
end $$;

-- ---- 3. completion: dry run, idempotent, wrong token -----------------------
do $$
declare c record; v text;
begin
  select * into c from claimed order by missed_call_id limit 1;
  v := telephony.complete_send(c.missed_call_id, c.claim_token, 'dry_run', true, 'unavailable',
                               '{"to":"966501000005","type":"template"}');
  assert v = 'skipped', v;
  assert telephony.complete_send(c.missed_call_id, c.claim_token, 'dry_run', true) is null, 'second completion is a no-op';
  assert (select count(*) from telephony.send_attempts where missed_call_id = c.missed_call_id) = 1;
  assert (select dry_run_at is not null and skip_reason = 'dry_run' and sent_at is null and wa_message_id is null
          from telephony.missed_calls where id = c.missed_call_id);
  select * into c from claimed order by missed_call_id desc limit 1;
  assert telephony.complete_send(c.missed_call_id, gen_random_uuid(), 'sent', false, null, null, 200, 'wamid.X') is null,
    'wrong claim token is refused';
  perform telephony.complete_send(c.missed_call_id, c.claim_token, 'dry_run', true, 'unavailable');
end $$;

-- ---- 4. live mode: missing template, retries + backoff, ambiguous, sent -----
update telephony.settings set dry_run = false;
select pg_temp.missed('s.notemplate', '0502000001');
do $$ begin
  perform telephony.claim_due(50);
  assert pg_temp.st('s.notemplate') = 'skipped/not_configured', pg_temp.st('s.notemplate');
end $$;

update telephony.settings set template_name = 'missed_call_ar';
select pg_temp.missed('s.retry', '0502000002') as retry_id \gset
do $$
declare c record; i int;
begin
  for i in 1..3 loop
    select * into c from telephony.claim_due(50) where missed_call_id = (select id from telephony.missed_calls where call_id = 's.retry');
    assert c.attempt_no = i, format('attempt %s claimed (got %s)', i, c.attempt_no);
    perform telephony.complete_send(c.missed_call_id, c.claim_token, 'retryable_error', false, 'no_order',
                                    '{}', 503, null, '131016', 'Service unavailable');
    if i < 3 then
      assert pg_temp.st('s.retry') = 'pending';
      assert (select next_attempt_at = now() + case i when 1 then interval '2 minutes' else interval '10 minutes' end
              from telephony.missed_calls where call_id = 's.retry'), 'backoff 2m then 10m';
      assert not exists (select 1 from telephony.claim_due(50) x where x.missed_call_id = c.missed_call_id),
        'not claimable before backoff elapses';
      update telephony.missed_calls set next_attempt_at = now() - interval '1 second' where call_id = 's.retry';
    end if;
  end loop;
  assert pg_temp.st('s.retry') = 'failed', 'failed after 3 attempts (1 + 2 retries)';
  assert (select count(*) from telephony.send_attempts where missed_call_id = c.missed_call_id) = 3;
end $$;

select pg_temp.missed('s.ambiguous', '0502000003');
select pg_temp.missed('s.sent', '0502000004');
do $$
declare c record;
begin
  for c in select * from telephony.claim_due(50) loop
    if c.caller_e164 = '+966502000003' then
      perform telephony.complete_send(c.missed_call_id, c.claim_token, 'ambiguous', false, 'no_order', '{}', null, null, 'network_error', 'TimeoutError');
    else
      perform telephony.complete_send(c.missed_call_id, c.claim_token, 'sent', false, 'no_order', '{}', 200, 'wamid.HBgM');
    end if;
  end loop;
  assert pg_temp.st('s.ambiguous') = 'failed', 'ambiguous is never retried';
  assert (select status = 'sent' and wa_message_id = 'wamid.HBgM' and sent_at = now()
          from telephony.missed_calls where call_id = 's.sent');
end $$;

-- ---- 5. a worker that died mid-send is swept to failed, never re-sent -------
select pg_temp.missed('s.stuck', '0502000005');
do $$ begin
  perform telephony.claim_due(50);
  assert pg_temp.st('s.stuck') = 'sending';
  update telephony.missed_calls set claimed_at = now() - interval '11 minutes' where call_id = 's.stuck';
  perform telephony.claim_due(50);
  assert pg_temp.st('s.stuck') = 'failed', pg_temp.st('s.stuck');
  assert (select error like 'ambiguous:%' from telephony.missed_calls where call_id = 's.stuck');
end $$;

-- ---- 6. send_attempts is append-only; access model --------------------------
do $$ begin
  begin
    delete from telephony.send_attempts;
    raise exception 'delete allowed';
  exception when insufficient_privilege then null;
  end;
  assert not has_table_privilege('anon', 'telephony.send_attempts', 'select');
  assert not has_function_privilege('authenticated', 'telephony.claim_due(integer)', 'execute');
  assert not has_function_privilege('anon', 'telephony.complete_send(bigint, uuid, text, boolean, text, jsonb, integer, text, text, text)', 'execute');
end $$;

\o
\echo '== final state =='
\pset footer off
select call_id, caller_e164, status, skip_reason, attempts, wa_message_id, left(error, 40) as error
from telephony.missed_calls where call_id like 's.%' order by id;

\echo '== ALL PHASE 3 SQL ASSERTIONS PASSED =='
rollback;
