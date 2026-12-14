-- Phase 3: run process-missed-calls every minute (pg_cron -> pg_net -> Edge
-- Function), the same pattern SMA uses for lazywait-sync.
--
-- Two Vault secrets are created by the OWNER after deploy (never in git):
--   mcwr_project_url     https://<PROJECT_REF>.supabase.co
--   mcwr_process_secret  the same value as the Edge Function secret
--                        PROCESS_MISSED_CALLS_SECRET
-- Until both exist, each tick does nothing and says so with a NOTICE.
-- Overlapping ticks are safe: claim_due uses FOR UPDATE SKIP LOCKED.
--
-- Nothing is sent while settings.enabled = false (default), and nothing real is
-- sent while settings.dry_run = true (default).

create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create or replace function telephony.invoke_processor()
returns bigint
language plpgsql set search_path = '' as $$
declare
  v_url    text;
  v_secret text;
begin
  select decrypted_secret into v_url    from vault.decrypted_secrets where name = 'mcwr_project_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'mcwr_process_secret';
  if v_url is null or v_secret is null then
    raise notice 'telephony.invoke_processor: Vault secrets mcwr_project_url / mcwr_process_secret not set; skipping';
    return null;
  end if;
  return net.http_post(
    url     := rtrim(v_url, '/') || '/functions/v1/process-missed-calls',
    headers := jsonb_build_object('Content-Type', 'application/json', 'X-Cron-Secret', v_secret),
    body    := '{}'::jsonb,
    timeout_milliseconds := 55000
  );
end;
$$;

revoke all on function telephony.invoke_processor() from public, anon, authenticated;

select cron.schedule(
  'telephony-process-missed-calls',
  '* * * * *',
  'select telephony.invoke_processor()'
);
