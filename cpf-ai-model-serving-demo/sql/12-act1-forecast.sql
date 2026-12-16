-- Act 1: the next 30 minutes per merchant, forecast by TTM from per-minute volumes. Preview function.
-- Forecasts start once a merchant has 20 minutes of traffic.
-- Run in:  catalog _env_prod, database default, pool card-auth-pool
--          (required: the AI function fails in any other catalog)

WITH
  volume AS (
    SELECT
      merchant_name,
      window_start,
      window_time,
      COUNT(*) AS authorizations
    FROM TABLE(
      TUMBLE(
        TABLE `kafka-cat`.`kafka-db`.`card_auth.authorizations`,
        DESCRIPTOR(`$rowtime`),
        INTERVAL '1' MINUTE
      )
    )
    GROUP BY
      merchant_name,
      window_start,
      window_end,
      window_time
  ),

  recent AS (
    SELECT *
    FROM volume
    WHERE window_time > CURRENT_TIMESTAMP - INTERVAL '4' HOUR
  ),

  forecast AS (
    SELECT
      merchant_name,
      window_start,
      authorizations,
      AI_FORECAST(
        CAST(authorizations AS DOUBLE),
        CAST(window_time AS TIMESTAMP(3)),
        JSON_OBJECT('model' VALUE 'ttm', 'horizon' VALUE 30)
      ) OVER (
        PARTITION BY merchant_name
        ORDER BY window_time
        RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      ) AS f
    FROM recent
  )

SELECT
  merchant_name,
  window_start,
  authorizations,
  ROUND(f.forecast[1].mean, 0)  AS next_min,
  ROUND(f.forecast[1].q10, 0)   AS next_min_low,
  ROUND(f.forecast[1].q90, 0)   AS next_min_high,
  ROUND(f.forecast[30].mean, 0) AS in_30min,
  ROUND(f.forecast[30].q10, 0)  AS in_30min_low,
  ROUND(f.forecast[30].q90, 0)  AS in_30min_high
FROM forecast;
