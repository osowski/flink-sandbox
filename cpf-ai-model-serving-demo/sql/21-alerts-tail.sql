-- Alerts as the detector writes them. Ad-hoc; open it before the attack and leave it up.
-- Run in:  catalog _env_prod, database default, pool card-auth-pool

SELECT
  alert_type,
  window_start,
  message
FROM `kafka-cat`.`kafka-db`.`card_auth.alerts`
  /*+ OPTIONS('scan.startup.mode' = 'latest-offset') */;
