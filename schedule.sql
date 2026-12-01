-- ACI Place: run the Fonzip checker every minute.
-- 1. First turn on the extensions "pg_cron" and "pg_net" (Database > Extensions).
-- 2. Replace YOUR-PROJECT and YOUR-POLL-TOKEN below, then run this in the SQL Editor.

select cron.schedule(
  'fonzip-poll',
  '* * * * *',
  $$
  select net.http_post(
    url     := 'https://YOUR-PROJECT.supabase.co/functions/v1/fonzip-poll?token=YOUR-POLL-TOKEN',
    headers := '{"Content-Type": "application/json"}'::jsonb,
    body    := '{}'::jsonb
  );
  $$
);

-- To stop it later:   select cron.unschedule('fonzip-poll');
-- To see recent runs: select * from cron.job_run_details order by start_time desc limit 20;
