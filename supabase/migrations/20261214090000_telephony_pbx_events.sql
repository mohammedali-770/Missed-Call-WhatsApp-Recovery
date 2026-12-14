-- Phase 1: raw Yeastar PBX webhook capture.
--
-- Schema `telephony` is private:
--   * it is NOT listed in config.toml [api].schemas, so PostgREST (the Data API)
--     never serves it;
--   * anon and authenticated get no privileges at all, and RLS is on with no
--     policies, so even a later mistake that exposes the schema returns nothing;
--   * only the Edge Function writes, over a direct Postgres connection
--     (SUPABASE_DB_URL), as the table owner. service_role gets SELECT/INSERT only,
--     for SQL-editor reads and future server code (no UPDATE/DELETE grant).
--
-- pbx_events is append-only: UPDATE, DELETE and TRUNCATE are refused by trigger,
-- whoever runs them. A retention job, if ever needed, must drop the trigger in its
-- own reviewed migration.

create schema if not exists telephony;
comment on schema telephony is
  'Yeastar PBX telephony data for missed-call recovery. Private: not exposed in the Data API; service role / owner only.';

revoke all on schema telephony from public, anon, authenticated;
grant usage on schema telephony to service_role;

create table telephony.pbx_events (
  id               bigint generated always as identity primary key,
  received_at      timestamptz not null default now(),
  -- Yeastar event id, e.g. 30012 = New CDR. Null only if the body was unparseable
  -- (possible only for rows kept with signature_valid = false while debugging).
  event_type       integer,
  -- Call identifier taken from the payload where the event carries one
  -- (see the function's extractCallId). Nullable: not every event has one.
  call_id          text,
  payload          jsonb not null,
  signature_valid  boolean not null,
  -- Idempotency key: SHA-256 (hex) of the exact raw request body. A PBX retry
  -- resends the same bytes, so it collapses to one row. Chosen over
  -- (event_type, call_id) because call-status events repeat per call; revisit
  -- once real payloads are captured (Phase 1 step 5).
  body_sha256      text not null,
  constraint pbx_events_body_sha256_key unique (body_sha256),
  constraint pbx_events_body_sha256_hex check (body_sha256 ~ '^[0-9a-f]{64}$')
);

comment on table telephony.pbx_events is
  'Append-only raw Yeastar webhook events. One row per distinct request body (body_sha256). Written only by the yeastar-webhook Edge Function.';

create index pbx_events_type_call_idx on telephony.pbx_events (event_type, call_id);
create index pbx_events_received_at_idx on telephony.pbx_events (received_at);

-- RLS on, no policies: anon/authenticated can never see or write a row. Writers
-- bypass RLS by role, not by policy: the Edge Function connects as the table
-- owner (postgres), and service_role has BYPASSRLS on Supabase.
alter table telephony.pbx_events enable row level security;

revoke all on telephony.pbx_events from public, anon, authenticated;
grant select, insert on telephony.pbx_events to service_role;

-- Append-only guard.
create or replace function telephony.reject_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'telephony.%: % is not allowed (append-only table)', tg_table_name, tg_op
    using errcode = '42501';
end;
$$;

revoke all on function telephony.reject_mutation() from public, anon, authenticated;

create trigger pbx_events_no_update_delete
  before update or delete on telephony.pbx_events
  for each row execute function telephony.reject_mutation();

create trigger pbx_events_no_truncate
  before truncate on telephony.pbx_events
  for each statement execute function telephony.reject_mutation();
