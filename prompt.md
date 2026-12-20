GOAL
Cut our BigQuery bill by moving features to ClickHouse, one at a time, starting with the one that saves the most. Repeat until a stop rule at the end applies.

INPUTS
- [SAVING_PERCENT]: how much of the current BigQuery bill we want to save, e.g. 20
- [CURRENT_BILL]: BigQuery cost per month, split into compute and storage
- [PRICING]: on-demand with price per TiB, or reservation with the price per slot-hour for autoscaled and for committed slots. Slots and commitments are read in Step 0.
- [COST_COLUMN]: total_bytes_billed if on-demand, total_slot_ms if reservation
- [PROJECT] and [REGION]: where the queries run. If there are several, run Step 0 for each and add up the results.
- [ADMIN_PROJECT]: only for reservations, the project that owns the reservations and commitments. If unknown, it is the part of reservation_id in JOBS before the colon.
- [LABEL_KEY]: the job label that names the feature
- [MAX_P95_MS]: slowest p95 we accept for a user query, in milliseconds
- [MAX_DATA_AGE]: oldest data we accept, in minutes
- [CLICKHOUSE]: Cloud or self-hosted, version, size, and prices for compute, storage and data transfer
- [TEST_BUDGET]: maximum spend for testing one feature
- [DAY_RATE]: cost of one engineer day
- [MAX_PAYBACK]: longest payback time we accept, in months
If an input is missing, ask me before you start.

DEFINITIONS
- Feature: all jobs with the same [LABEL_KEY] value. Jobs without that label belong to the user or service account that ran them.
- User query: a SELECT that a person or an application waits for.
- Build job: a job that writes a table the feature uses.
- Data age: the time between a row arriving in the source system and being visible in ClickHouse.
- Net saving: the BigQuery cost per month we stop paying, minus the increase in our total ClickHouse bill per month.
- Payback: one-off cost (backfill, parallel running, engineer days x [DAY_RATE]) divided by net saving per month.
- Commitment: slots we agreed to pay for until a fixed date, whether we use them or not.

RULES
1. Priority, if two things conflict: correct results, then [MAX_P95_MS] and [MAX_DATA_AGE], then net saving, then effort.
2. Label every number MEASURED, CALCULATED (measured values x list prices) or ESTIMATED. Never base a verdict on an ESTIMATED number.
3. Never change or delete anything in BigQuery. Give me the exact steps and I will do it.
4. Where a step says APPROVAL, stop and wait until I write "approved". Also stop before any action that would exceed [TEST_BUDGET].
5. Dry-run every BigQuery query first and show the bytes it will process. If on-demand, also set maximum bytes billed.
6. Look up ClickHouse features, defaults and limits in the docs for our version. Don't rely on memory.
7. If anything here is unclear, or you lack access or data, ask. Don't guess.

ACCESS CHECK (before Step 0)
Run each test below. Access counts as given only if the test works. Show me a table: access, needed from which step, works yes or no, and the exact command to grant it if it's missing. I grant it, you never do. Ask for nothing beyond this list, and never ask me to paste a password or key into the chat.

BigQuery:
   a. Run queries. Role: BigQuery Job User on [PROJECT], and on [ADMIN_PROJECT] for reservations. Test: SELECT 1. Needed from Step 0.
   b. See everyone's jobs. Role: BigQuery Resource Viewer on [PROJECT]. Test: read one row from INFORMATION_SCHEMA.JOBS. Needed from Step 0.
   c. Only for reservations: see reservations and commitments. Role: BigQuery Resource Viewer on [ADMIN_PROJECT]. Test: read INFORMATION_SCHEMA.RESERVATIONS and INFORMATION_SCHEMA.CAPACITY_COMMITMENTS there. Needed from Step 0. If both are empty, ask me whether [ADMIN_PROJECT] and [REGION] are right before you conclude that there are none.
   d. See table sizes. Role: BigQuery Metadata Viewer on [PROJECT]. Test: read one row from INFORMATION_SCHEMA.TABLE_STORAGE. Needed from Step 0.
   e. Read the data. Role: BigQuery Data Viewer, only on the datasets the feature uses. Test: a dry run of one of its queries. Needed from Step 1.
   f. Row-level or column-level security: ask me whether any of the feature's tables use it. If so, you may see only part of the data without an error, and every comparison would be wrong. Stop until I have solved it.

ClickHouse, with a user of its own, never the default or an admin user:
   g. Work in one test database: SELECT, INSERT, TRUNCATE, CREATE TABLE, CREATE VIEW, DROP TABLE, DROP VIEW and ALTER TABLE on that database only. Test: create a small table, add a row, read it and drop the table. Needed from Step 2.
   h. Read the query log: SELECT on system.query_log and system.parts. Test: read one row from each, and from the query log of all replicas if there is more than one. Needed from Step 3.
   i. Clear caches: SYSTEM DROP CACHE. Test: CHECK GRANT SYSTEM DROP CACHE ON *.*. Needed from Step 3. If you can't have it, skip the cold-cache number. It doesn't count for the verdict.
   j. Read the files to load: the privilege to read from S3 or GCS, plus read access to the bucket. Test: read one row from a test file. Needed from Step 2.

Moving the data (after the APPROVAL in Step 2):
   k. The account that exports from BigQuery needs BigQuery Data Viewer on the datasets, BigQuery Job User on [PROJECT], and write access to one bucket.
   l. Creating a ClickPipe is done by me, in ClickHouse Cloud.

Bills: I give you the BigQuery and ClickHouse bills. You don't need billing access.
Don't start a step while access it needs is missing.

STEP 0: RANK THE FEATURES
1. Run this query to split the last 30 days of BigQuery compute by feature:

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

2. Check the total.
   - On-demand: tib_billed x price, minus the free tier, must be within 5% of the compute cost on the bill for the same days. If not, stop and tell me.
   - Reservation: billed slot-hours are higher than used slot-hours, so split the actual compute bill by pct_of_cost.
   - Both: if some jobs have a reservation_id and others don't, the project uses both pricing models. Run the query once for each group, with the matching [COST_COLUMN], and add up the results in money.
3. Only for reservations: read what we are committed to pay. The end date is only in the second view, so use both:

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

   - If an end date is empty or in the past, ask me to look it up in the console.
   - Read baseline (slot_capacity) and autoscale.max_slots per reservation from INFORMATION_SCHEMA.RESERVATIONS.
   - Put every commitment that renews by itself (renewal_plan is not NONE) and ends within 6 months at the top of your answer, with its end date. If we don't change the renewal plan before that date, we are committed again and the saving is lost for that period.
4. Take the features that together make up 90% of the cost. For each, work out the BigQuery cost we would stop paying:
   - On-demand: the bytes billed for all its jobs.
   - Reservation, autoscaled slots: we stop paying for these right away. For each minute, take the smaller of the slots the feature used (JOBS_TIMELINE) and the autoscaled slots billed (RESERVATIONS_TIMELINE), and add them up. This is an upper limit. The real bill at the end decides.
   - Reservation, baseline slots not covered by a commitment: from the day I lower the baseline. Count only the slots I confirm.
   - Reservation, committed slots: we pay for them until commitment_end_time, used or not, and can't cancel earlier. Count 0 until that date. After it, count only the slots I confirm we won't renew.
   - Tables and their build jobs: only if nothing else has read them in the last 180 days. Check referenced_tables. JOBS only shows queries run in this project, so ask me about other projects, exports and tools. If several features read a table, count its cost only for the last of them to move.
5. Estimate the ClickHouse cost. Show the cost of the smallest service that can run on its own line. For each feature, show what it adds in compute, storage, ingestion and data transfer. Write down every assumption.
6. Rank the features by estimated net saving over the next 12 months, highest first, leaving out the cost of the smallest service. Use 12 months because a commitment can delay the saving. For each feature, also show the net saving per month now and after each commitment ends. Show a running total that starts at minus that cost. Features that would save nothing stay on BigQuery.
APPROVAL: the ranking and the first feature.

STEP 1: QUERYING DATA
1. Find the key queries. Set [FEATURE] to the approved feature and run the query below. A query is a key query if AT LEAST ONE of these is true:
   - it is among the most expensive queries that together make up 90% of the feature's cost
   - its average queue time (start_time - creation_time) is above the average of all interactive queries in the project
   - its p95 wait (end_time - creation_time) is above [MAX_P95_MS]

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

   - Show which of the three reasons applies to each query (the last three columns).
   - A row with an empty query_hash can hold several different queries. Look at those one by one.
   - If tib_billed is empty because of row-level security, use total_slot_ms as [COST_COLUMN].
2. List all other queries of the feature from the last 180 days, including cache hits. They don't shape the design, but they must move too.
3. Measure peak concurrency: the highest number of the feature's user queries that were open (created but not finished) at the same moment in the last 30 days, including cache hits.
4. List the columns the feature's queries use. Only these columns move. Over the full period the queries read, measure:
   - for every column: the number of NULLs, and for numbers and dates also the minimum and maximum
   - for every filter column and every string column: distinct values with APPROX_COUNT_DISTINCT, without sampling
   - for every filter column: the share of the feature's cost from queries that filter on it
5. Design the ClickHouse tables with these rules:
   - ORDER BY, design A: take the filter columns with the highest cost share, 5 at most, and sort them from fewest to most distinct values. For a time column, use the largest unit that still matches the filters: day, hour, or the exact time.
   - ORDER BY, design B: the same columns, but the one with the highest cost share comes first.
   - Why both: a filter that skips the first key column still works well if that column has few distinct values, and badly if it has many. Step 3 decides. Existing columns can't be reordered in the key later without rebuilding the table.
   - Strings: LowCardinality(String) below 10,000 distinct values, otherwise String.
   - Integers: the smallest type that holds 10 times the current minimum and maximum. Keep IDs at 64 bits.
   - NUMERIC and BIGNUMERIC: Decimal with the same number of decimals.
   - TIMESTAMP: DateTime64(6, 'UTC'). DATE: Date if every value is between 1970 and 2148, otherwise Date32.
   - NULLs: if a column has no NULLs, don't make it Nullable. If it has NULLs, make it Nullable, unless you can show that no query result changes. Key columns can't be Nullable by default, so replace NULL there with a value that never occurs, and adjust the queries.
   - Engine: MergeTree if rows are only added. ReplacingMergeTree if rows are updated, and then read it with FINAL.
   - Partitions: none, unless we delete or replace data by period. Then one partition per period, 1,000 at most.
   - STRUCT: one column per field. ARRAY: keep as an array, unless a query filters or joins on its elements. Then use a separate table.
   - Joins: keep them. Remove one only as a fix in Step 3.
   - Materialized views: none in the first design. Add one only as a fix in Step 3.
6. Rewrite all the feature's queries. These behave differently in ClickHouse by default, so check each one in every query:
   - Outer joins fill missing values with 0 or '' instead of NULL. Set join_use_nulls = 1.
   - SUM, MIN and MAX over no rows return 0 for non-Nullable numbers. BigQuery returns NULL.
   - x / 0 returns inf or nan for integers and floats. BigQuery returns an error.
   - Integer overflow wraps around. BigQuery returns an error.
   - ORDER BY puts NULLs last. BigQuery puts them first in ascending order.
   - toDayOfWeek returns 1 for Monday. BigQuery's DAYOFWEEK returns 1 for Sunday.
   - Decimal division keeps the decimals of the first number and cuts off the rest (20.00 / 3.00 = 6.66). Convert the first number to more decimals before dividing.
   - Dates are cut in the time zone of the column or server. BigQuery uses UTC unless the query names a time zone.
APPROVAL: the list of queries, designs A and B, and the rewritten queries.

STEP 2: STORING DATA
1. For each source table, measure rows added, updated and deleted per day, and how late rows arrive.
2. Compare these options: ClickPipes (ClickHouse Cloud only), scheduled export to GCS or S3 and load from there, querying Iceberg tables in place, and writing from the source system straight to ClickHouse. For each, state:
   - the data age it can reach
   - cost per month, including BigQuery export queries and data transfer
   - whether it handles updates and deletes
   - whether it is generally available or in preview
   - what happens when a load fails
3. Drop every option that can't meet [MAX_DATA_AGE], can't handle the changes measured in point 1, or is in preview. Recommend the cheapest one left. If two are within 10% of each other, take the one with fewer parts to run.
4. Describe the backfill, the ongoing load, and how to repeat a failed load without creating duplicates.
APPROVAL: the loading method and the cost of the test.
5. Load the test data into designs A and B: every full day, up to yesterday, that the feature's user queries look back on. Then start the ongoing load.
6. Compare the loaded days with BigQuery: rows per day, NULLs per column, minimum and maximum per column, the sum of every number column, and exact distinct counts of the IDs. Any difference must be fixed before Step 3.

STEP 3: BENCHMARK
1. Choose 5 sets of real parameters per query from the last 30 days: the most common one, the one that read the most data, and 3 random ones. If a query ran with fewer, use them all. Replace "now" and "today" with fixed times inside the loaded days.
2. CORRECT RESULTS. Run every query of the feature once per parameter set in both systems, with the BigQuery result cache off. All must match:
   - same number of rows and the same values, in the same order if the query has an ORDER BY
   - integers, strings, dates and booleans: identical
   - decimals: identical after rounding to the decimals the feature shows
   - floats: relative difference of at most 0.000001
   - approximate functions: use the exact version in both systems for this test
   - queries that can return different rows each time (LIMIT without a full ORDER BY, ANY_VALUE): make the order complete in both systems for this test
3. SPEED. Test designs A and B with the ongoing load running, use_query_cache = 0 and use_query_condition_cache = 0:
   - Run all user queries together, in proportion to how often they really run, at the peak concurrency from Step 1, until each has run at least 100 times. Measure from sending the query to receiving the last row.
   - The p95 of every user query must be at or below [MAX_P95_MS]. This is the only speed number that counts for the verdict.
   - For information only, show the BigQuery p95 from Step 1 next to it, and the first run after clearing the ClickHouse caches.
4. DATA AGE. Measure it for 24 hours with the ongoing load running. The highest value must be at or below [MAX_DATA_AGE].
5. FIXES. If a test fails, or you see a way to make ClickHouse cheaper, look at EXPLAIN indexes = 1 and at read_rows and memory_usage in system.query_log on all replicas. Change one thing, then repeat tests 2, 3 and 4. Do this 3 times at most. Allowed fixes: ORDER BY, a projection, removing a join, a materialized view (with backfill, because it only processes new inserts), or the service size.
6. Keep the design that passes all tests at the lowest ClickHouse cost.
7. NET SAVING. Calculate it for that design:
   - BigQuery cost we stop paying, by the rules in Step 0 point 4, per month now and after each commitment ends
   - minus the increase in the total ClickHouse bill: compute at the size that passed, for every hour the service has to run, plus storage, backups, ingestion and data transfer
   The first feature also carries the cost of the smallest service, so its net saving can be negative.
   Also calculate the payback.

VERDICT (exactly one)
- MIGRATE: tests 2, 3 and 4 pass for every query, net saving is above 0 now, and payback is at most [MAX_PAYBACK].
- HOLD UNTIL [DATE]: the tests pass, but net saving is above 0 only after a commitment ends. Give the date, and the last day to change its renewal plan. Plan the switch so the feature is off BigQuery by the end date. The payback starts on that date and must be at most [MAX_PAYBACK].
- HOLD FOR [FEATURES]: the tests pass, but net saving or payback only works together with other features. Name them. Nothing is switched until their combined calculated net saving is above 0 and their combined payback is at most [MAX_PAYBACK]. From then on, their verdict is MIGRATE.
- STAY ON BIGQUERY: everything else, including a feature that is faster but not cheaper.
Nothing passes "almost" or "mostly". One failed query means the test failed.
APPROVAL: the verdict.

SWITCHING (only after MIGRATE or HOLD UNTIL is approved)
Write the exact steps for me:
1. Backfill the full history and repeat the comparison from Step 2 point 6.
2. Run both systems in parallel for 14 days and compare all results daily. Any difference restarts the 14 days.
3. Switch the feature to ClickHouse. Keep the BigQuery side running for 7 more days so we can switch back.
4. Turn off the feature's BigQuery jobs, delete the tables nothing else reads, lower the baseline and maximum slots, and set the renewal plan of commitments we no longer need to NONE. The saving starts here.

A FEATURE IS DONE ONLY WHEN ALL OF THESE ARE TRUE
[ ] The verdict was MIGRATE, or a HOLD whose condition is now met, and I approved it.
[ ] 14 days in parallel without a single difference.
[ ] The Step 0 query shows no BigQuery jobs for this feature.
[ ] Tables that nothing else reads are deleted, and slots we no longer need are no longer billed.
[ ] One full calendar month after that, the net saving is confirmed with the real BigQuery and ClickHouse bills and is above 0. For HOLD FOR features, the combined saving of the group counts.
If one box is not ticked, the feature is NOT DONE. Say which one and what is missing.

AFTER EACH FEATURE
Update this table: feature, verdict, estimated net saving, calculated net saving, net saving confirmed on the bill, done yes or no. Add up the confirmed savings. Then repeat Step 0 for the remaining features and propose the next one. Once a feature has moved, the cost of the smallest service is already paid, so don't count it again.

STOP WHEN
- the confirmed net savings reach [SAVING_PERCENT]% of [CURRENT_BILL], or
- no remaining feature has an estimated net saving above 0 and a payback of at most [MAX_PAYBACK].

Start with Step 0.
