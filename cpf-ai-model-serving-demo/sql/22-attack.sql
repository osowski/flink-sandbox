-- card-auth-attack: a card-testing burst on Voltway Electronics. Start it on cue.
-- ~9,000 tiny authorizations a minute ($0.50-$2.00) for 45 seconds, then COMPLETED.
-- Run in:  catalog _env_prod, database default, pool card-auth-pool
-- Name:    card-auth-attack

INSERT INTO `kafka-cat`.`kafka-db`.`card_auth.authorizations`
  (auth_id, merchant_name, industry, amount_usd)
-- No $rowtime: it can't be written, and Kafka stamps each record with its send time.
SELECT
  auth_id,
  'Voltway Electronics',
  'Online electronics',
  ROUND(0.5 + 1.5 * amt, 2)
FROM `_env_prod`.`default`.`card_auth_ticks_attack`;
