-- Step 0.1: split the last 30 days of BigQuery compute by feature.
-- Placeholders: [PROJECT], [REGION], [LABEL_KEY], [COST_COLUMN]
SELECT
  COALESCE(
    (SELECT value FROM UNNEST(labels) WHERE key = '[LABEL_KEY]' LIMIT 1),
    user_email) AS feature,
  COUNT(*) AS runs,
  SUM(total_slot_ms) / 3600000 AS slot_hours,
  SUM(total_bytes_billed) / POW(1024, 4) AS tib_billed,
  ROUND(100 * SUM([COST_COLUMN]) / SUM(SUM([COST_COLUMN])) OVER (), 1) AS pct_of_cost
FROM `[PROJECT]`.`region-[REGION]`.INFORMATION_SCHEMA.JOBS
WHERE creation_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
  AND job_type = 'QUERY'
  AND IFNULL(statement_type, '') != 'SCRIPT'
GROUP BY feature
ORDER BY pct_of_cost DESC
