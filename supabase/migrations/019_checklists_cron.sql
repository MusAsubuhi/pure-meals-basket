-- 07:00 in Nairobi, Monday to Saturday, and again at 08:00 for anyone the first run could not reach (nobody is emailed twice). The second line opens the day's lists even if the email function fails.
select cron.schedule('pmb-checklists', '0 4,5 * * 1-6', $c$
  select net.http_post(url := 'https://pwzdbuzwblgflpadbfxv.supabase.co/functions/v1/pmb-checklist-morning',
    headers := jsonb_build_object('Content-Type','application/json','x-pmb-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'pmb_notify_secret')),
    body := '{}'::jsonb)
$c$);
select cron.schedule('pmb-checklists-open', '30 3 * * 1-6', $c$select pmb.ck_open_all(pmb.ck_today_date())$c$);
