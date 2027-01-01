-- Every twenty minutes from 08:00 to 11:40 in Nairobi, so a greeting approved during the morning still goes. Nobody gets two.
select cron.schedule('pmb-greetings', '0,20,40 5-8 * * *', $c$
  select net.http_post(url := 'https://pwzdbuzwblgflpadbfxv.supabase.co/functions/v1/pmb-greetings-morning',
    headers := jsonb_build_object('Content-Type','application/json','x-pmb-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'pmb_notify_secret')),
    body := '{}'::jsonb)
$c$);
