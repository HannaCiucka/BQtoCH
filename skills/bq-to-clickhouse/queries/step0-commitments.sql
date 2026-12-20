-- Step 0.3 (reservations only): what we are committed to pay.
-- The end date is only in CAPACITY_COMMITMENT_CHANGES, so both views are used.
-- Placeholders: [ADMIN_PROJECT], [REGION]
WITH last_change AS (
  SELECT capacity_commitment_id, commitment_end_time
  FROM `[ADMIN_PROJECT]`.`region-[REGION]`.INFORMATION_SCHEMA.CAPACITY_COMMITMENT_CHANGES
  WHERE commitment_end_time IS NOT NULL
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY capacity_commitment_id ORDER BY change_timestamp DESC) = 1
)
SELECT
  c.capacity_commitment_id, c.edition, c.slot_count,
  c.commitment_plan, c.renewal_plan, l.commitment_end_time
FROM `[ADMIN_PROJECT]`.`region-[REGION]`.INFORMATION_SCHEMA.CAPACITY_COMMITMENTS AS c
LEFT JOIN last_change AS l USING (capacity_commitment_id)
WHERE c.state = 'ACTIVE'
ORDER BY l.commitment_end_time
