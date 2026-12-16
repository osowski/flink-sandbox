-- Act 1: the raw authorizations as they arrive. Ad-hoc; started before the demo.
-- Run in:  catalog _env_prod, database default, pool card-auth-pool

SELECT
  `$rowtime`    AS authorized_at,
  merchant_name,
  industry,
  amount_usd,
  auth_id
FROM `kafka-cat`.`kafka-db`.`card_auth.authorizations`
  /*+ OPTIONS('scan.startup.mode' = 'latest-offset') */;
