-- Step 1.1: find the key queries of one feature.
-- Placeholders: [PROJECT], [REGION], [LABEL_KEY], [FEATURE], [COST_COLUMN], [MAX_P95_MS]
WITH jobs AS (
  SELECT
    query_info.query_hashes.normalized_literals AS query_hash,
    query, priority, total_slot_ms, total_bytes_billed,
    TIMESTAMP_DIFF(start_time, creation_time, MILLISECOND) AS queue_ms,
    TIMESTAMP_DIFF(end_time, creation_time, MILLISECOND) AS wait_ms,
    COALESCE(
      (SELECT value FROM UNNEST(labels) WHERE key = '[LABEL_KEY]' LIMIT 1),
      user_email) = '[FEATURE]' AS is_feature
  FROM `[PROJECT]`.`region-[REGION]`.INFORMATION_SCHEMA.JOBS
  WHERE creation_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
    AND job_type = 'QUERY' AND state = 'DONE' AND error_result IS NULL
    AND cache_hit IS NOT TRUE
    AND IFNULL(statement_type, '') != 'SCRIPT'
),
baseline AS (
  SELECT AVG(queue_ms) AS project_avg_queue_ms
  FROM jobs WHERE priority = 'INTERACTIVE'
),
by_query AS (
  SELECT
    query_hash,
    COUNT(*) AS runs,
    SUM(total_slot_ms) / 3600000 AS slot_hours,
    SUM(total_bytes_billed) / POW(1024, 4) AS tib_billed,
    SUM(IFNULL([COST_COLUMN], 0)) AS cost_units,
    AVG(IF(priority = 'INTERACTIVE', queue_ms, NULL)) AS avg_queue_ms,
    APPROX_QUANTILES(wait_ms, 100)[OFFSET(95)] AS p95_wait_ms,
    ANY_VALUE(query) AS sample_query
  FROM jobs WHERE is_feature
  GROUP BY query_hash
),
ranked AS (
  SELECT *,
    RANK() OVER (ORDER BY runs DESC) AS rank_runs,
    RANK() OVER (ORDER BY slot_hours DESC) AS rank_slots,
    RANK() OVER (ORDER BY tib_billed DESC) AS rank_bytes,
    SUM(cost_units) OVER () AS total_cost,
    SUM(cost_units) OVER (ORDER BY cost_units DESC, query_hash
      ROWS UNBOUNDED PRECEDING) AS running_cost
  FROM by_query CROSS JOIN baseline
)
SELECT *,
  running_cost - cost_units < 0.9 * total_cost AS in_top_90_cost,
  avg_queue_ms > project_avg_queue_ms AS queues_above_average,
  p95_wait_ms > [MAX_P95_MS] AS p95_above_limit
FROM ranked
WHERE running_cost - cost_units < 0.9 * total_cost
   OR avg_queue_ms > project_avg_queue_ms
   OR p95_wait_ms > [MAX_P95_MS]
ORDER BY cost_units DESC
