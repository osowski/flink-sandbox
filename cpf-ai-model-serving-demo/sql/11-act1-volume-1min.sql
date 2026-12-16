-- Act 1: authorizations per merchant per minute, since the generators started and live.
-- Run in:  catalog _env_prod, database default, pool card-auth-pool

SELECT
  window_start,
  merchant_name,
  industry,
  COUNT(*)                         AS authorizations,
  ROUND(AVG(amount_usd), 2)        AS avg_ticket
FROM TABLE(
  TUMBLE(
    TABLE `kafka-cat`.`kafka-db`.`card_auth.authorizations`,
    DESCRIPTOR(`$rowtime`),
    INTERVAL '1' MINUTE
  )
)
GROUP BY
  window_start,
  window_end,
  merchant_name,
  industry;
