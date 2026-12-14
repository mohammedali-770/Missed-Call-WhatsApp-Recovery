-- Phase 3: sender state machine (dry run by default).
--
-- process-missed-calls (Edge Function, every minute via pg_cron) does:
--   1. telephony.claim_due(n)      in ONE statement: locks due 'pending' rows with
--                                  FOR UPDATE SKIP LOCKED, re-runs every DB-side
--                                  check, and moves each passing row to 'sending'
--                                  with a fresh claim_token and attempts + 1;
--   2. outside the database        order lookup, then WhatsApp send (or, in
--                                  dry run, nothing is sent);
--   3. telephony.complete_send()   records the outcome. It needs the row to still
--                                  be 'sending' with the same claim_token, so a
--                                  claim completes once; an append-only
--                                  send_attempts row (unique per missed call and
--                                  attempt number) is the log, dry runs included.
--
-- WHY A 'sending' STATE: the WhatsApp Cloud API has no idempotency key, so
-- "never sent twice" is enforced by state, not by Meta:
--   * a row leaves 'pending' only under its row lock, once per attempt;
--   * two runs can never claim the same row (SKIP LOCKED + the state change);
--   * calls to the same number are serialized (transaction advisory lock), and a
--     row already 'sending' counts toward cooldown, so two missed calls from one
--     number cannot both be sent;
--   * a retry happens ONLY after a definite "not sent" answer from Meta (429/5xx
--     or a known transient error). A timeout or dropped connection is ambiguous
--     (Meta may still deliver), so it ends in 'failed', never in a retry;
--   * a row stuck in 'sending' (worker died mid-send) is swept to 'failed' as
--     ambiguous after 10 minutes, never back to 'pending'.
-- The idempotency key per missed call is (missed_call_id, attempt_no) on
-- send_attempts, plus claim_token on the row.
--
-- Time: all instants are timestamptz; cooldown is in hours. Times shown to people
-- are converted with AT TIME ZONE 'Asia/Riyadh'.

-- ---------------------------------------------------------------------------
-- missed_calls: sender columns and the 'sending' state
-- ---------------------------------------------------------------------------
alter table telephony.missed_calls
  drop constraint missed_calls_status_check,
  add constraint missed_calls_status_check
    check (status in ('pending', 'sending', 'sent', 'skipped', 'cancelled', 'failed')),
  add column attempts        integer not null default 0 check (attempts between 0 and 3),
  add column next_attempt_at timestamptz,
  add column claimed_at      timestamptz,
  add column claim_token     uuid,
  -- set when a dry run "would have sent": lets cooldown behave realistically in
  -- dry run without pretending anything was sent.
  add column dry_run_at      timestamptz,
  add constraint missed_calls_sending_shape
    check (status <> 'sending' or (claim_token is not null and claimed_at is not null)),
  add constraint missed_calls_sent_shape
    check (status <> 'sent' or (wa_message_id is not null and sent_at is not null));

create index missed_calls_sending_idx on telephony.missed_calls (claimed_at) where status = 'sending';
create index missed_calls_caller_sent_idx on telephony.missed_calls (caller_e164, sent_at) where sent_at is not null;

-- ---------------------------------------------------------------------------
-- settings: sender options
-- ---------------------------------------------------------------------------
alter table telephony.settings
  -- Orders are placed at the Lazywait online store, and no order source is
  -- connected yet, so the check is OFF by default: a live send does not wait
  -- for it. Turn it on once an order lookup exists; then, if the lookup cannot
  -- answer, a live send is skipped with 'order_check_unavailable' rather than
  -- risk messaging someone who just ordered. Dry runs always log the result.
  add column order_check_required boolean not null default false,
  -- Optional dynamic part of the template's URL button (e.g. an attribution ref).
  -- Null (default) = the button URL is static, set in the template itself
  -- (https://order.lazywait.com/store/spicymeal), and no parameter is sent.
  -- '{id}' is replaced with the missed_calls id.
  add column template_url_param text;

-- ---------------------------------------------------------------------------
-- send_attempts: append-only log of every attempt, dry runs included
-- ---------------------------------------------------------------------------
create table telephony.send_attempts (
  id               bigint generated always as identity primary key,
  missed_call_id   bigint not null references telephony.missed_calls (id),
  attempt_no       integer not null check (attempt_no between 1 and 3),
  created_at       timestamptz not null default now(),
  dry_run          boolean not null,
  outcome          text not null check (outcome in (
                     'dry_run', 'sent', 'retryable_error', 'permanent_error', 'ambiguous',
                     'ordered', 'order_check_unavailable', 'not_configured')),
  order_check      text check (order_check in ('no_order', 'ordered', 'unavailable')),
  to_e164          text not null,
  -- The exact Graph API request body (no credentials) that was, or would be, sent.
  request          jsonb,
  http_status      integer,
  wa_message_id    text,
  error_code       text,
  error_message    text,
  constraint send_attempts_once unique (missed_call_id, attempt_no)
);
comment on table telephony.send_attempts is
  'Append-only log of every send attempt (dry runs included). unique(missed_call_id, attempt_no) is the per-call idempotency key.';
create index send_attempts_created_idx on telephony.send_attempts (created_at);

create trigger send_attempts_no_update_delete
  before update or delete on telephony.send_attempts
  for each row execute function telephony.reject_mutation();
create trigger send_attempts_no_truncate
  before truncate on telephony.send_attempts
  for each statement execute function telephony.reject_mutation();

-- ---------------------------------------------------------------------------
-- answered_since: did this number have an ANSWERED call (inbound from them, or
-- our outbound callback to them) that started after p_since?
-- Uses extract_call(), so it is as provisional as detection is.
-- ---------------------------------------------------------------------------
create or replace function telephony.answered_since(p_e164 text, p_since timestamptz)
returns boolean
language plpgsql stable set search_path = '' as $$
declare
  ev record; x record; cfg telephony.settings%rowtype; party text;
begin
  select * into cfg from telephony.settings where id;
  -- A CDR is pushed when the call ENDS, so any call that started after p_since
  -- was received after p_since.
  for ev in
    select e.event_type, e.payload, e.received_at
    from telephony.pbx_events e
    where e.received_at >= p_since and e.event_type = 30012 and e.signature_valid
  loop
    select * into x from telephony.extract_call(ev.event_type, ev.payload, cfg.queue_numbers);
    continue when not x.is_candidate or not x.answered;
    continue when coalesce(x.called_at, ev.received_at) <= p_since;
    party := case x.direction when 'inbound' then x.caller_raw
                              when 'outbound' then x.callee_raw end;
    continue when party is null;
    if (select c.e164 from telephony.classify_caller(party) c) = p_e164 then
      return true;
    end if;
  end loop;
  return false;
end;
$$;

-- ---------------------------------------------------------------------------
-- claim_due
-- ---------------------------------------------------------------------------
create or replace function telephony.claim_due(p_limit integer default 20)
returns table (
  missed_call_id  bigint,
  claim_token     uuid,
  attempt_no      integer,
  caller_e164     text,
  called_at       timestamptz,
  dry_run         boolean,
  order_check_required boolean,
  template_name   text,
  template_lang   text,
  template_url_param text
)
language plpgsql set search_path = '' as $$
declare
  cfg telephony.settings%rowtype;
  r   telephony.missed_calls%rowtype;
  v_reason text;
  v_status text;
begin
  -- 1. Sweep claims that never completed: ambiguous, so failed, never retried.
  update telephony.missed_calls mc
     set status = 'failed', claim_token = null,
         error = 'ambiguous: claimed at ' || mc.claimed_at || ' and no outcome was recorded; not retried'
   where mc.status = 'sending' and mc.claimed_at < now() - interval '10 minutes';

  select * into cfg from telephony.settings where id;

  for r in
    select * from telephony.missed_calls m
     where m.status = 'pending' and m.send_after <= now()
       and coalesce(m.next_attempt_at, '-infinity') <= now()
     order by m.send_after, m.id
     for update skip locked
     limit greatest(p_limit, 0)
  loop
    -- Serialize per number across concurrent runs. If another run holds this
    -- number right now, leave the row pending for the next tick.
    continue when not pg_try_advisory_xact_lock(hashtextextended('telephony.mc:' || r.caller_e164, 0));

    v_reason := null; v_status := 'skipped';
    if not cfg.enabled then
      v_reason := 'disabled';
    elsif exists (select 1 from telephony.opt_outs o where o.caller_e164 = r.caller_e164) then
      v_reason := 'opted_out';
    elsif telephony.answered_since(r.caller_e164, r.called_at) then
      v_status := 'cancelled'; v_reason := 'answered_after_call';
    elsif exists (
      select 1 from telephony.missed_calls o
       where o.caller_e164 = r.caller_e164 and o.id <> r.id
         and (   o.status = 'sending'
              or o.sent_at > now() - make_interval(hours => cfg.cooldown_hours)
              or (cfg.dry_run and o.dry_run_at > now() - make_interval(hours => cfg.cooldown_hours)))
    ) then
      v_reason := 'cooldown';
    elsif not cfg.dry_run and nullif(btrim(cfg.template_name), '') is null then
      v_reason := 'not_configured';
    end if;

    if v_reason is not null then
      update telephony.missed_calls m
         set status = v_status, skip_reason = v_reason, next_attempt_at = null
       where m.id = r.id;
      continue;
    end if;

    update telephony.missed_calls m
       set status = 'sending', claimed_at = now(), claim_token = gen_random_uuid(),
           attempts = m.attempts + 1, next_attempt_at = null
     where m.id = r.id
     returning m.id, m.claim_token, m.attempts, m.caller_e164, m.called_at
          into missed_call_id, claim_token, attempt_no, caller_e164, called_at;
    dry_run := cfg.dry_run;
    order_check_required := cfg.order_check_required;
    template_name := cfg.template_name;
    template_lang := cfg.template_lang;
    template_url_param := cfg.template_url_param;
    return next;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------------
-- complete_send. Returns the row's new status, or null if the claim is no longer
-- valid (already completed, swept, or a wrong token): nothing is changed then.
-- ---------------------------------------------------------------------------
create or replace function telephony.complete_send(
  p_missed_call_id bigint,
  p_claim_token    uuid,
  p_outcome        text,
  p_dry_run        boolean,
  p_order_check    text default null,
  p_request        jsonb default null,
  p_http_status    integer default null,
  p_wa_message_id  text default null,
  p_error_code     text default null,
  p_error_message  text default null
)
returns text
language plpgsql set search_path = '' as $$
declare
  r telephony.missed_calls%rowtype;
  v_err text;
  v_status text;
begin
  select * into r from telephony.missed_calls m
   where m.id = p_missed_call_id for update;
  if not found or r.status <> 'sending' or r.claim_token is distinct from p_claim_token then
    return null;
  end if;
  if p_outcome = 'sent' and p_wa_message_id is null then
    raise exception 'complete_send: outcome sent requires a wa_message_id';
  end if;

  insert into telephony.send_attempts
    (missed_call_id, attempt_no, dry_run, outcome, order_check, to_e164, request,
     http_status, wa_message_id, error_code, error_message)
  values
    (r.id, r.attempts, p_dry_run, p_outcome, p_order_check, r.caller_e164, p_request,
     p_http_status, p_wa_message_id, p_error_code, left(p_error_message, 500));

  v_err := nullif(concat_ws(' ', p_error_code, left(p_error_message, 300)), '');

  update telephony.missed_calls m set
    claim_token = null,
    status = case p_outcome
      when 'sent'                    then 'sent'
      when 'dry_run'                 then 'skipped'
      when 'ordered'                 then 'cancelled'
      when 'order_check_unavailable' then 'skipped'
      when 'not_configured'          then 'skipped'
      when 'retryable_error'         then case when r.attempts < 3 then 'pending' else 'failed' end
      else 'failed' end,
    skip_reason = case p_outcome
      when 'dry_run'                 then 'dry_run'
      when 'ordered'                 then 'ordered_after_call'
      when 'order_check_unavailable' then 'order_check_unavailable'
      when 'not_configured'          then 'not_configured'
      else m.skip_reason end,
    wa_message_id = coalesce(p_wa_message_id, m.wa_message_id),
    sent_at       = case when p_outcome = 'sent' then now() else m.sent_at end,
    dry_run_at    = case when p_outcome = 'dry_run' then now() else m.dry_run_at end,
    -- Backoff before retry 1 and retry 2: 2 and 10 minutes.
    next_attempt_at = case when p_outcome = 'retryable_error' and r.attempts < 3
                           then now() + case r.attempts when 1 then interval '2 minutes'
                                                        else interval '10 minutes' end end,
    error = case when p_outcome in ('retryable_error', 'permanent_error', 'ambiguous')
                 then v_err else m.error end
  where m.id = r.id
  returning m.status into v_status;
  return v_status;
end;
$$;

-- ---------------------------------------------------------------------------
-- Access
-- ---------------------------------------------------------------------------
alter table telephony.send_attempts enable row level security;
revoke all on telephony.send_attempts from public, anon, authenticated;
grant select on telephony.send_attempts to service_role;

revoke all on function
  telephony.answered_since(text, timestamptz),
  telephony.claim_due(integer),
  telephony.complete_send(bigint, uuid, text, boolean, text, jsonb, integer, text, text, text)
  from public, anon, authenticated;
