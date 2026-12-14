-- 24-hour callback recovery: after a message, did the same number call again
-- within 24 hours, and did they get through (answered)? Mirrors the call-center
-- dashboard's "called again / reached" recovery, anchored at the message time
-- (sent_at, or dry_run_at for the dry-run baseline).
--
-- telephony.calls: one parsed row per call (event 30012), written by the same
-- AFTER INSERT trigger as detection, through extract_call(), so it is exactly as
-- provisional as detection is and is refreshed by reprocess_events().
-- answered_since() (send-time cancel check) now reads it too.
--
-- Note: "called again" counts any INBOUND call from the number. Restricting it to
-- queue 6400 needs the queue field that 30012 does not document; revisit with
-- the real test-call payloads, together with extract_call().

create table telephony.calls (
  call_id          text primary key,
  source_event_id  bigint not null references telephony.pbx_events (id),
  direction        text,          -- inbound | outbound | internal | ...
  answered         boolean not null,
  party_raw        text,          -- the external party: caller if inbound, callee if outbound
  party_e164       text,          -- Saudi mobile, normalized; null otherwise
  started_at       timestamptz not null,
  wait_seconds     integer,
  updated_at       timestamptz not null default now()
);
comment on table telephony.calls is
  'Parsed PBX calls (one per call_id, from event 30012) for callback and answered-after checks. Derived from pbx_events; rebuilt by reprocess_events().';
create index calls_party_started_idx on telephony.calls (party_e164, started_at) where party_e164 is not null;

create or replace function telephony.record_call(p_event_id bigint, p_refresh boolean default false)
returns void
language plpgsql set search_path = '' as $$
declare
  ev telephony.pbx_events%rowtype; cfg telephony.settings%rowtype; x record; v_party text;
begin
  select * into ev from telephony.pbx_events where id = p_event_id;
  if not found or not ev.signature_valid then return; end if;
  select * into cfg from telephony.settings where id;
  select * into x from telephony.extract_call(ev.event_type, ev.payload, cfg.queue_numbers);
  if not x.is_candidate then return; end if;
  v_party := case x.direction when 'inbound' then x.caller_raw when 'outbound' then x.callee_raw end;

  insert into telephony.calls as c
    (call_id, source_event_id, direction, answered, party_raw, party_e164, started_at, wait_seconds)
  values
    (x.call_id, ev.id, x.direction, coalesce(x.answered, false), v_party,
     (select cc.e164 from telephony.classify_caller(v_party) cc),
     coalesce(x.called_at, ev.received_at), x.wait_seconds)
  on conflict (call_id) do update
     set direction = excluded.direction, answered = excluded.answered,
         party_raw = excluded.party_raw, party_e164 = excluded.party_e164,
         started_at = excluded.started_at, wait_seconds = excluded.wait_seconds,
         updated_at = now()
   where p_refresh;
end;
$$;

-- Trigger: record the call AND detect a missed call. Each step is isolated, so
-- one failing never stops the other, and neither ever fails the webhook insert.
create or replace function telephony.on_pbx_event_detect()
returns trigger language plpgsql set search_path = '' as $$
begin
  begin
    perform telephony.record_call(new.id, false);
  exception when others then
    raise warning 'telephony.record_call(%) failed: % %', new.id, sqlstate, sqlerrm;
  end;
  begin
    perform telephony.detect_from_event(new.id, false);
  exception when others then
    raise warning 'telephony.detect_from_event(%) failed: % %', new.id, sqlstate, sqlerrm;
  end;
  return null;
end;
$$;

create or replace function telephony.reprocess_events(p_since timestamptz default '-infinity')
returns table (events_seen integer, missed_calls_written integer)
language plpgsql set search_path = '' as $$
declare
  r record; n_seen integer := 0; n_written integer := 0; v bigint;
begin
  for r in select id from telephony.pbx_events where received_at >= p_since order by id loop
    n_seen := n_seen + 1;
    perform telephony.record_call(r.id, true);
    v := telephony.detect_from_event(r.id, true);
    if v is not null then n_written := n_written + 1; end if;
  end loop;
  return query select n_seen, n_written;
end;
$$;

-- Backfill from anything already captured.
select telephony.record_call(id, false) from telephony.pbx_events order by id;

-- Send-time check, now from telephony.calls (same rule as before).
create or replace function telephony.answered_since(p_e164 text, p_since timestamptz)
returns boolean
language sql stable set search_path = '' as $$
  select exists (
    select 1 from telephony.calls c
    where c.party_e164 = p_e164 and c.answered
      and c.direction in ('inbound', 'outbound')
      and c.started_at > p_since)
$$;

-- ---------------------------------------------------------------------------
-- Report: v_missed_call_recovery gains the callback columns (appended).
-- A message counts toward callback_* only once its 24h window has closed;
-- callback_window_open says how many of the day's messages are still open.
-- ---------------------------------------------------------------------------
create or replace view telephony.v_missed_call_recovery as
with mc as (
  select m.*, (m.called_at at time zone 'Asia/Riyadh')::date as day,
         coalesce(m.sent_at, m.dry_run_at) as message_at
  from telephony.missed_calls m
),
ro as (
  select r.missed_call_id,
         count(*) filter (where r.kind = 'sent')                                  as sent_orders,
         sum(r.total) filter (where r.kind = 'sent')                              as sent_value,
         count(*) filter (where r.kind = 'dry_run')                               as dry_orders,
         sum(r.total) filter (where r.kind = 'dry_run')                           as dry_value
  from telephony.recovered_orders r
  where coalesce(lower(r.order_status), '') <> 'cancelled'
  group by r.missed_call_id
),
cb as (
  select mc.id,
         mc.message_at + interval '24 hours' <= now() as window_closed,
         exists (select 1 from telephony.calls c
                 where c.party_e164 = mc.caller_e164 and c.direction = 'inbound'
                   and c.started_at > mc.message_at
                   and c.started_at <= mc.message_at + interval '24 hours') as called_again,
         exists (select 1 from telephony.calls c
                 where c.party_e164 = mc.caller_e164 and c.direction = 'inbound' and c.answered
                   and c.started_at > mc.message_at
                   and c.started_at <= mc.message_at + interval '24 hours') as reached
  from mc
  where mc.message_at is not null and (mc.status = 'sent' or mc.skip_reason = 'dry_run')
)
select
  mc.day,
  count(*)                                                        as missed_calls,
  count(*) filter (where mc.status = 'sent')                      as messages_sent,
  count(*) filter (where mc.status = 'skipped')                   as skipped,
  coalesce((select jsonb_object_agg(s.skip_reason, s.n order by s.skip_reason)
            from (select m2.skip_reason, count(*) as n from mc m2
                  where m2.day = mc.day and m2.status = 'skipped' group by 1) s), '{}'::jsonb)
                                                                  as skipped_by_reason,
  count(*) filter (where mc.status = 'cancelled')                 as cancelled,
  count(*) filter (where mc.skip_reason = 'answered_after_call')  as cancelled_answered,
  count(*) filter (where mc.skip_reason = 'ordered_after_call')   as cancelled_ordered,
  count(*) filter (where mc.status = 'failed')                    as failed,
  count(*) filter (where mc.status in ('pending', 'sending'))     as in_progress,
  case when bool_or(mc.status = 'sent' and mc.attributed_at is not null)
       then coalesce(sum(ro.sent_orders), 0) end                  as recovered_orders,
  case when bool_or(mc.status = 'sent' and mc.attributed_at is not null)
       then count(*) filter (where ro.sent_orders > 0) end        as recovered_customers,
  case when bool_or(mc.status = 'sent' and mc.attributed_at is not null)
       then coalesce(sum(ro.sent_value), 0)::numeric(12, 2) end   as recovered_order_value,
  round(count(*) filter (where ro.sent_orders > 0)::numeric
        / nullif(count(*) filter (where mc.status = 'sent' and mc.attributed_at is not null), 0), 4)
                                                                  as recovery_rate,
  count(*) filter (where mc.skip_reason = 'dry_run')              as dry_run_would_send,
  case when bool_or(mc.skip_reason = 'dry_run' and mc.attributed_at is not null)
       then coalesce(sum(ro.dry_orders), 0) end                   as dry_run_orders_2h,
  case when bool_or(mc.skip_reason = 'dry_run' and mc.attributed_at is not null)
       then coalesce(sum(ro.dry_value), 0)::numeric(12, 2) end    as dry_run_order_value,
  count(*) filter (where (mc.status = 'sent' or mc.skip_reason = 'dry_run') and mc.attributed_at is null)
                                                                  as attribution_pending,
  -- 24h callback recovery (closed windows only)
  count(*) filter (where mc.status = 'sent' and cb.window_closed and cb.called_again)
                                                                  as callback_called_again_24h,
  count(*) filter (where mc.status = 'sent' and cb.window_closed and cb.reached)
                                                                  as callback_reached_24h,
  round(count(*) filter (where mc.status = 'sent' and cb.window_closed and cb.reached)::numeric
        / nullif(count(*) filter (where mc.status = 'sent' and cb.window_closed), 0), 4)
                                                                  as callback_reached_rate_24h,
  count(*) filter (where mc.skip_reason = 'dry_run' and cb.window_closed and cb.called_again)
                                                                  as dry_run_called_again_24h,
  count(*) filter (where mc.skip_reason = 'dry_run' and cb.window_closed and cb.reached)
                                                                  as dry_run_reached_24h,
  round(count(*) filter (where mc.skip_reason = 'dry_run' and cb.window_closed and cb.reached)::numeric
        / nullif(count(*) filter (where mc.skip_reason = 'dry_run' and cb.window_closed), 0), 4)
                                                                  as dry_run_reached_rate_24h,
  count(*) filter (where cb.id is not null and not cb.window_closed)
                                                                  as callback_window_open
from mc
left join ro on ro.missed_call_id = mc.id
left join cb on cb.id = mc.id
group by mc.day;

comment on view telephony.v_missed_call_recovery is
  'Missed-call recovery by Riyadh calendar day of the missed call. recovered_* = non-cancelled orders (Lazywait online store) within 2h after a real message, NULL while unmeasured; callback_* = the number called again / was answered on an inbound call within 24h after a real message (closed windows only); dry_run_* = the same after a would-be message (baseline). Orders final when attribution_pending = 0; callbacks final when callback_window_open = 0.';

-- Access (unchanged model): private table, reader role sees views only.
alter table telephony.calls enable row level security;
revoke all on telephony.calls from public, anon, authenticated, telephony_report_reader;
grant select on telephony.calls to service_role;
revoke all on telephony.v_missed_call_recovery from public, anon, authenticated;
grant select on telephony.v_missed_call_recovery to telephony_report_reader, service_role;

revoke all on function telephony.record_call(bigint, boolean) from public, anon, authenticated;
