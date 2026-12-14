-- Phase 2: missed-call detection.
--
-- pbx_events --(AFTER INSERT trigger)--> telephony.detect_from_event(id)
--   --> telephony.extract_call(payload)   ALL payload knowledge lives here
--   --> telephony.classify_caller(raw)    phone normalization / skip reasons
--   --> INSERT telephony.missed_calls ... ON CONFLICT (call_id) DO NOTHING
--
-- PROVISIONAL, by design: extract_call() reads only fields documented for
-- event 30012 (Call End Details Notification). The docs give no queue number
-- and no wait time, so:
--   * queue: matched only when msg.call_to is one of settings.queue_numbers.
--     Otherwise the match is UNKNOWN and the row is recorded as
--     status 'skipped', skip_reason 'queue_unverified', so it is visible
--     but can never be messaged;
--   * wait_seconds: call_duration - talk_duration (includes IVR time).
-- Both are settled from the real test-call payloads (Phase 1 step 5). Then only
-- extract_call() changes, and reprocess_events() re-runs detection.
--
-- Same access model as pbx_events: private schema, RLS on with no policies,
-- no anon/authenticated privileges, functions not executable by them.

alter default privileges in schema telephony revoke execute on functions from public;

-- ---------------------------------------------------------------------------
-- settings (single row)
-- ---------------------------------------------------------------------------
create table telephony.settings (
  id                boolean primary key default true constraint settings_single_row check (id),
  enabled           boolean   not null default false,
  dry_run           boolean   not null default true,
  delay_minutes     integer   not null default 3   check (delay_minutes between 0 and 1440),
  min_wait_seconds  integer   not null default 5   check (min_wait_seconds between 0 and 3600),
  cooldown_hours    integer   not null default 24  check (cooldown_hours between 0 and 720),
  template_name     text,
  template_lang     text      not null default 'ar',
  queue_numbers     text[]    not null default '{6400}' check (cardinality(queue_numbers) > 0),
  updated_at        timestamptz not null default now()
);
comment on table telephony.settings is
  'Single-row configuration for missed-call recovery. enabled=false and dry_run=true by default; only the owner flips them.';
insert into telephony.settings default values;

-- ---------------------------------------------------------------------------
-- opt_outs
-- ---------------------------------------------------------------------------
create table telephony.opt_outs (
  caller_e164  text primary key check (caller_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  created_at   timestamptz not null default now()
);
comment on table telephony.opt_outs is 'Numbers that are never messaged.';

-- ---------------------------------------------------------------------------
-- missed_calls
-- ---------------------------------------------------------------------------
create table telephony.missed_calls (
  id               bigint generated always as identity primary key,
  call_id          text not null,
  -- The PBX event this row was detected from (first one wins).
  source_event_id  bigint not null references telephony.pbx_events (id),
  caller_raw       text,
  caller_e164      text check (caller_e164 ~ '^\+9665[0-9]{8}$'),
  called_at        timestamptz not null,
  wait_seconds     integer check (wait_seconds >= 0),
  status           text not null
                   check (status in ('pending', 'sent', 'skipped', 'cancelled', 'failed')),
  skip_reason      text,
  send_after       timestamptz,
  wa_message_id    text,
  sent_at          timestamptz,
  error            text,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  constraint missed_calls_call_id_key unique (call_id),
  -- pending rows must be sendable; skipped rows must say why.
  constraint missed_calls_pending_shape check (
    status <> 'pending' or (caller_e164 is not null and send_after is not null)),
  constraint missed_calls_skipped_reason check (
    status not in ('skipped', 'cancelled') or skip_reason is not null)
);
comment on table telephony.missed_calls is
  'One row per detected missed inbound queue call (call_id unique). Written by detect_from_event(); status advanced by the sender (Phase 3).';

create index missed_calls_pending_idx on telephony.missed_calls (send_after) where status = 'pending';
create index missed_calls_caller_idx on telephony.missed_calls (caller_e164, called_at);
create index missed_calls_called_at_idx on telephony.missed_calls (called_at);

create or replace function telephony.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

create trigger missed_calls_touch before update on telephony.missed_calls
  for each row execute function telephony.touch_updated_at();
create trigger settings_touch before update on telephony.settings
  for each row execute function telephony.touch_updated_at();

-- ---------------------------------------------------------------------------
-- Caller classification. Saudi mobiles only: every accepted form collapses to
-- +9665XXXXXXXX. Mirrors SMA _shared/whatsapp.ts normalizeSaudiPhoneE164, plus
-- the anonymous/extension handling of the call-center dashboard's
-- normalizeCaller (extensions are <= 6 digits).
-- Returns (e164, skip_reason); exactly one of them is non-null.
-- ---------------------------------------------------------------------------
create or replace function telephony.classify_caller(p_raw text, out e164 text, out skip_reason text)
language plpgsql immutable set search_path = '' as $$
declare
  s text;
begin
  s := btrim(coalesce(p_raw, ''));
  -- Arabic-Indic and Persian digits -> ASCII.
  s := translate(s, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789');
  if s = '' then
    skip_reason := 'no_caller_id'; return;
  end if;
  -- Anything that is not phone punctuation: "anonymous", "unknown", SIP URIs...
  if s !~ '^[0-9+ ().-]+$' then
    skip_reason := 'withheld_caller'; return;
  end if;
  s := regexp_replace(s, '[ ().-]', '', 'g');
  if position('+' in substr(s, 2)) > 0 then
    skip_reason := 'invalid_number'; return;
  end if;
  s := ltrim(s, '+');
  if s ~ '^0+$' then
    skip_reason := 'withheld_caller'; return;
  end if;
  if length(s) <= 6 then
    skip_reason := 'internal_extension'; return;
  end if;
  if s like '00%' then s := substr(s, 3); end if;   -- IDD prefix
  if s like '966%' then
    s := substr(s, 4);
  elsif s !~ '^0?5' and length(s) > 10 then
    skip_reason := 'not_saudi_number'; return;      -- foreign, e.g. 971..., 44...
  end if;
  if s like '0%' then s := substr(s, 2); end if;    -- national trunk prefix
  if s ~ '^5[0-9]{8}$' then
    e164 := '+966' || s; return;
  end if;
  skip_reason := 'not_saudi_mobile';                 -- landline, 800/920, short codes
end;
$$;

-- ---------------------------------------------------------------------------
-- extract_call: the ONLY place that knows Yeastar payload fields.
-- PROVISIONAL until the Phase 1 step 5 test calls (see header).
-- ---------------------------------------------------------------------------
create or replace function telephony.extract_call(
  p_event_type   integer,
  p_payload      jsonb,
  p_queue_numbers text[],
  out is_candidate boolean,   -- an event we detect from at all
  out call_id      text,
  out inbound      boolean,
  out direction    text,      -- 'inbound' | 'outbound' | 'internal' | other, lowercased
  out answered     boolean,
  out caller_raw   text,
  out callee_raw   text,
  out called_at    timestamptz,
  out wait_seconds integer,
  out queue_match  boolean    -- true / false / null = unknown
)
language plpgsql stable set search_path = '' as $$
declare
  m        jsonb;
  v_status text;
  v_start  text;
  v_dur    integer;
  v_talk   integer;
begin
  is_candidate := false;
  -- Only 30012 Call End Details Notification ("New CDR") for now.
  if p_event_type is distinct from 30012 then return; end if;

  m := p_payload -> 'msg';
  if jsonb_typeof(m) = 'string' then
    begin m := (m #>> '{}')::jsonb; exception when others then return; end;
  end if;
  if jsonb_typeof(m) is distinct from 'object' then return; end if;

  call_id := nullif(btrim(m ->> 'call_id'), '');
  if call_id is null then return; end if;
  is_candidate := true;

  -- Documented: type internal | inbound | outbound (casing varies in the docs).
  direction := lower(btrim(coalesce(m ->> 'type', '')));
  inbound := direction = 'inbound';
  -- Documented: ANSWERED | NO ANSWER | BUSY | VOICEMAIL | ABANDONED.
  v_status := upper(btrim(coalesce(m ->> 'status', '')));
  answered := v_status = 'ANSWERED';
  caller_raw := m ->> 'call_from';
  callee_raw := m ->> 'call_to';

  -- time_start is "YYYY-MM-DD HH:MM:SS" with no zone; taken as PBX local time,
  -- assumed Asia/Riyadh (to verify against received_at with real calls).
  v_start := replace(btrim(coalesce(m ->> 'time_start', '')), '/', '-');
  if v_start ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$' then
    called_at := v_start::timestamp at time zone 'Asia/Riyadh';
  end if;

  if (m ->> 'call_duration') ~ '^\d+$' then v_dur := (m ->> 'call_duration')::integer; end if;
  if (m ->> 'talk_duration') ~ '^\d+$' then v_talk := (m ->> 'talk_duration')::integer; end if;
  if v_dur is not null then
    wait_seconds := greatest(v_dur - coalesce(v_talk, 0), 0);
  end if;

  -- 30012 has no queue field. call_to = a configured queue is a clear match;
  -- anything else is unknown, never "not our queue", until real data says so.
  if btrim(coalesce(m ->> 'call_to', '')) = any (p_queue_numbers) then
    queue_match := true;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- detect_from_event: idempotent. Returns the missed_calls id it created or
-- refreshed, or null when the event is not a missed inbound queue call.
-- p_refresh = true (reprocess only) re-evaluates an existing row that is still
-- 'skipped' or 'pending' and has never been sent; anything further along is
-- never touched.
-- ---------------------------------------------------------------------------
create or replace function telephony.detect_from_event(p_event_id bigint, p_refresh boolean default false)
returns bigint
language plpgsql set search_path = '' as $$
declare
  ev   telephony.pbx_events%rowtype;
  cfg  telephony.settings%rowtype;
  x    record;
  c    record;
  v_status      text;
  v_skip        text;
  v_called_at   timestamptz;
  v_id          bigint;
begin
  select * into ev from telephony.pbx_events where id = p_event_id;
  if not found or not ev.signature_valid then return null; end if;
  select * into cfg from telephony.settings where id;

  select * into x from telephony.extract_call(ev.event_type, ev.payload, cfg.queue_numbers);
  if not x.is_candidate then return null; end if;

  -- Not a missed inbound call at all: nothing to record.
  if not x.inbound or x.answered then return null; end if;
  -- Accidental hang-ups (spec: below min_wait_seconds is not a missed call).
  -- Unknown wait is kept, so a missing field can't hide calls.
  if x.wait_seconds is not null and x.wait_seconds < cfg.min_wait_seconds then return null; end if;
  if x.queue_match is false then return null; end if;

  v_called_at := coalesce(x.called_at, ev.received_at);
  select * into c from telephony.classify_caller(x.caller_raw);

  if x.queue_match is null then
    v_status := 'skipped'; v_skip := 'queue_unverified';
  elsif c.e164 is null then
    v_status := 'skipped'; v_skip := c.skip_reason;
  else
    v_status := 'pending'; v_skip := null;
  end if;

  insert into telephony.missed_calls as mc
    (call_id, source_event_id, caller_raw, caller_e164, called_at, wait_seconds,
     status, skip_reason, send_after)
  values
    (x.call_id, ev.id, x.caller_raw, c.e164, v_called_at, x.wait_seconds,
     v_status, v_skip,
     case when v_status = 'pending' then v_called_at + make_interval(mins => cfg.delay_minutes) end)
  on conflict (call_id) do update
     set caller_raw   = excluded.caller_raw,
         caller_e164  = excluded.caller_e164,
         called_at    = excluded.called_at,
         wait_seconds = excluded.wait_seconds,
         status       = excluded.status,
         skip_reason  = excluded.skip_reason,
         send_after   = excluded.send_after
   where p_refresh
     and mc.status in ('skipped', 'pending')
     and mc.wa_message_id is null and mc.sent_at is null
  returning id into v_id;
  return v_id;
end;
$$;

-- Trigger: detection must never make the webhook fail (a failed insert means a
-- 500 and endless PBX retries), so errors are reported as a WARNING in the
-- Postgres log and the raw event is still stored. reprocess_events() can re-run it.
create or replace function telephony.on_pbx_event_detect()
returns trigger language plpgsql set search_path = '' as $$
begin
  begin
    perform telephony.detect_from_event(new.id, false);
  exception when others then
    raise warning 'telephony.detect_from_event(%) failed: % %', new.id, sqlstate, sqlerrm;
  end;
  return null;
end;
$$;

create trigger pbx_events_detect after insert on telephony.pbx_events
  for each row execute function telephony.on_pbx_event_detect();

-- Re-run detection over captured events (after extract_call changes).
create or replace function telephony.reprocess_events(p_since timestamptz default '-infinity')
returns table (events_seen integer, missed_calls_written integer)
language plpgsql set search_path = '' as $$
declare
  r record; n_seen integer := 0; n_written integer := 0; v bigint;
begin
  for r in select id from telephony.pbx_events where received_at >= p_since order by id loop
    n_seen := n_seen + 1;
    v := telephony.detect_from_event(r.id, true);
    if v is not null then n_written := n_written + 1; end if;
  end loop;
  return query select n_seen, n_written;
end;
$$;

-- ---------------------------------------------------------------------------
-- Access: same model as pbx_events.
-- ---------------------------------------------------------------------------
alter table telephony.settings     enable row level security;
alter table telephony.opt_outs     enable row level security;
alter table telephony.missed_calls enable row level security;

revoke all on telephony.settings, telephony.opt_outs, telephony.missed_calls
  from public, anon, authenticated;
grant select, update on telephony.settings to service_role;
grant select, insert, delete on telephony.opt_outs to service_role;
grant select, insert, update on telephony.missed_calls to service_role;

revoke all on function
  telephony.touch_updated_at(), telephony.classify_caller(text),
  telephony.extract_call(integer, jsonb, text[]),
  telephony.detect_from_event(bigint, boolean), telephony.on_pbx_event_detect(),
  telephony.reprocess_events(timestamptz)
  from public, anon, authenticated;
grant execute on function
  telephony.classify_caller(text), telephony.reprocess_events(timestamptz)
  to service_role;
