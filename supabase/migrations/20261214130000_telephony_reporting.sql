-- Phase 5: recovery reporting.
--
-- "Recovered order" = an order from the same number placed within 2 hours after
-- the WhatsApp message (missed_calls.sent_at). Orders are placed at the Lazywait
-- online store, outside this project, so they are copied in per message once its
-- window has closed: process-missed-calls calls telephony.attribution_due(), asks
-- the order lookup for that number's orders in the window, and stores them with
-- telephony.record_attribution(). The window is enforced HERE, not trusted from
-- the endpoint.
--
-- NO ORDER SOURCE IS CONNECTED YET (Lazywait has not confirmed a way to list
-- orders by phone). Until a day has at least one attributed message, its
-- recovered_* columns are NULL ("unknown"), never 0, so a dashboard cannot
-- report "no recoveries" when the truth is "not measured".
--
-- Dry-run rows (skip_reason 'dry_run') are attributed the same way, from
-- dry_run_at, and reported in SEPARATE columns: orders that came with no
-- message are the baseline that real recovery should be compared against.
--
-- Days are calendar days in Asia/Riyadh of the missed call (called_at).

alter table telephony.missed_calls
  add column attributed_at timestamptz;   -- set once orders for its window were fetched

create table telephony.recovered_orders (
  id              bigint generated always as identity primary key,
  missed_call_id  bigint not null references telephony.missed_calls (id),
  -- 'sent' = after a real message; 'dry_run' = after a would-be message (baseline)
  kind            text not null check (kind in ('sent', 'dry_run')),
  order_ref       text not null,          -- order id in the ordering system
  order_number    text,
  ordered_at      timestamptz not null,
  total           numeric(12, 2),
  order_status    text,
  recorded_at     timestamptz not null default now(),
  constraint recovered_orders_once unique (missed_call_id, order_ref)
);
comment on table telephony.recovered_orders is
  'Orders placed by the messaged number within 2 hours after the (real or dry-run) message. Append-only copy; the ordering system (Lazywait) is the source of truth.';
create index recovered_orders_mc_idx on telephony.recovered_orders (missed_call_id);

create trigger recovered_orders_no_update_delete
  before update or delete on telephony.recovered_orders
  for each row execute function telephony.reject_mutation();
create trigger recovered_orders_no_truncate
  before truncate on telephony.recovered_orders
  for each statement execute function telephony.reject_mutation();

create index missed_calls_attribution_idx on telephony.missed_calls (coalesce(sent_at, dry_run_at))
  where attributed_at is null and (status = 'sent' or skip_reason = 'dry_run');

-- Messages whose 2-hour window has closed and whose orders were not fetched yet.
create or replace function telephony.attribution_due(p_limit integer default 20)
returns table (missed_call_id bigint, caller_e164 text, window_start timestamptz, window_end timestamptz)
language sql stable set search_path = '' as $$
  select m.id, m.caller_e164, w.s, w.s + interval '2 hours'
  from telephony.missed_calls m
  cross join lateral (select coalesce(m.sent_at, m.dry_run_at) as s) w
  where m.attributed_at is null
    and (m.status = 'sent' or m.skip_reason = 'dry_run')
    and w.s <= now() - interval '2 hours'
  order by w.s
  limit greatest(p_limit, 0)
$$;

-- p_orders: [{"order_ref","order_number","created_at","total","status"}, ...]
-- Idempotent: repeated or concurrent calls add nothing twice. Returns how many
-- orders inside the window were recorded by THIS call.
create or replace function telephony.record_attribution(p_missed_call_id bigint, p_orders jsonb)
returns integer
language plpgsql set search_path = '' as $$
declare
  m telephony.missed_calls%rowtype;
  v_start timestamptz; v_kind text; n integer;
begin
  select * into m from telephony.missed_calls where id = p_missed_call_id for update;
  if not found then return 0; end if;
  if m.status = 'sent' then v_start := m.sent_at; v_kind := 'sent';
  elsif m.skip_reason = 'dry_run' then v_start := m.dry_run_at; v_kind := 'dry_run';
  else return 0;
  end if;
  if jsonb_typeof(p_orders) is distinct from 'array' then
    raise exception 'record_attribution: p_orders must be a JSON array';
  end if;

  insert into telephony.recovered_orders
    (missed_call_id, kind, order_ref, order_number, ordered_at, total, order_status)
  select m.id, v_kind, o->>'order_ref', o->>'order_number', (o->>'created_at')::timestamptz,
         nullif(o->>'total', '')::numeric, o->>'status'
  from jsonb_array_elements(p_orders) o
  where nullif(o->>'order_ref', '') is not null
    and (o->>'created_at')::timestamptz >= v_start
    and (o->>'created_at')::timestamptz <  v_start + interval '2 hours'
  on conflict (missed_call_id, order_ref) do nothing;
  get diagnostics n = row_count;

  update telephony.missed_calls set attributed_at = now()
   where id = m.id and attributed_at is null;
  return n;
end;
$$;

-- ---------------------------------------------------------------------------
-- The report. Read-only; one row per Riyadh calendar day that had a missed call.
-- Cancelled orders are not counted as recovered. recovered_* is NULL until at
-- least one of the day's messages has been attributed (see header).
-- ---------------------------------------------------------------------------
create or replace view telephony.v_missed_call_recovery as
with mc as (
  select m.*, (m.called_at at time zone 'Asia/Riyadh')::date as day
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
  -- dry-run baseline: would-be messages and the orders that came anyway
  count(*) filter (where mc.skip_reason = 'dry_run')              as dry_run_would_send,
  case when bool_or(mc.skip_reason = 'dry_run' and mc.attributed_at is not null)
       then coalesce(sum(ro.dry_orders), 0) end                   as dry_run_orders_2h,
  case when bool_or(mc.skip_reason = 'dry_run' and mc.attributed_at is not null)
       then coalesce(sum(ro.dry_value), 0)::numeric(12, 2) end    as dry_run_order_value,
  -- messages whose order window is still open or not fetched yet: the
  -- recovered_* figures for this day are not final while this is > 0
  count(*) filter (where (mc.status = 'sent' or mc.skip_reason = 'dry_run') and mc.attributed_at is null)
                                                                  as attribution_pending
from mc
left join ro on ro.missed_call_id = mc.id
group by mc.day;

comment on view telephony.v_missed_call_recovery is
  'Missed-call recovery by Riyadh calendar day of the missed call. recovered_* = non-cancelled orders (Lazywait online store) from the same number within 2h after a real message, NULL while unmeasured; dry_run_* = the same after a would-be message (baseline). Figures for a day are final when attribution_pending = 0.';

-- Long form of the same outcomes, for charts.
create or replace view telephony.v_missed_call_outcomes as
select (m.called_at at time zone 'Asia/Riyadh')::date as day, m.status, m.skip_reason as reason, count(*) as calls
from telephony.missed_calls m
group by 1, 2, 3;

-- ---------------------------------------------------------------------------
-- Access. The views run with their owner's rights (the default), so a reader
-- sees ONLY the aggregates, never phone numbers. They are in the private
-- telephony schema, which the Data API does not serve, so this is not the
-- exposed-SECURITY-DEFINER-view case the Security Advisor warns about.
-- The dashboard gets a NOLOGIN group role; the owner creates a login for it:
--   create role call_center_dashboard login password '...' in role telephony_report_reader;
-- ---------------------------------------------------------------------------
alter table telephony.recovered_orders enable row level security;
revoke all on telephony.recovered_orders from public, anon, authenticated;
grant select on telephony.recovered_orders to service_role;

revoke all on telephony.v_missed_call_recovery, telephony.v_missed_call_outcomes from public, anon, authenticated;

do $$ begin
  create role telephony_report_reader nologin;
exception when duplicate_object then null;
end $$;
grant usage on schema telephony to telephony_report_reader;
grant select on telephony.v_missed_call_recovery, telephony.v_missed_call_outcomes
  to telephony_report_reader, service_role;

revoke all on function
  telephony.attribution_due(integer), telephony.record_attribution(bigint, jsonb)
  from public, anon, authenticated;
