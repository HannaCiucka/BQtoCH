---
name: bq-to-clickhouse
description: Cut a BigQuery bill by migrating features to ClickHouse one at a time, highest saving first. Ranks features by net saving (including slot commitments), designs and benchmarks ClickHouse tables, and gives a MIGRATE / HOLD / STAY verdict with approval gates. Use when the user wants to reduce BigQuery cost, migrate BigQuery workloads or features to ClickHouse, compare BigQuery vs ClickHouse cost, or asks "/bq-to-clickhouse".
---

# BigQuery → ClickHouse: migrate by savings

## Goal

Cut the BigQuery bill by moving features to ClickHouse, one at a time, starting with the one that saves the most. Repeat until a [stop rule](#stop-when) applies.

A feature only moves if the **total** bill (BigQuery + ClickHouse) goes down. Faster but not cheaper → stays on BigQuery.

## Workflow at a glance

| Phase | What happens | Ends with |
|---|---|---|
| [Inputs](#inputs) | Collect all inputs | — |
| [Access check](#access-check-before-step-0) | Test every permission | Access table |
| [Step 0: Rank](#step-0-rank-the-features) | Split BigQuery cost by feature, read commitments, rank by net saving | **APPROVAL** |
| [Step 1: Query](#step-1-querying-data) | Find key queries, design tables A and B, rewrite queries | **APPROVAL** |
| [Step 2: Store](#step-2-storing-data) | Choose loading method, load test data, compare | **APPROVAL** (before loading) |
| [Step 3: Benchmark](#step-3-benchmark) | Correctness, speed, data age, net saving | — |
| [Verdict](#verdict-exactly-one) | MIGRATE / HOLD / STAY | **APPROVAL** |
| [Switching](#switching-only-after-migrate-or-hold-until-is-approved) | Exact steps for the user | — |
| [Done check](#a-feature-is-done-only-when-all-of-these-are-true) → [Next feature](#after-each-feature) | Confirm on real bills, pick next | — |

---

## Inputs

| Input | Meaning |
|---|---|
| `[SAVING_PERCENT]` | How much of the current BigQuery bill we want to save, e.g. 20 |
| `[CURRENT_BILL]` | BigQuery cost per month, split into compute and storage |
| `[PRICING]` | On-demand with price per TiB, or reservation with the price per slot-hour for autoscaled and for committed slots. Slots and commitments are read in Step 0. |
| `[COST_COLUMN]` | `total_bytes_billed` if on-demand, `total_slot_ms` if reservation |
| `[PROJECT]`, `[REGION]` | Where the queries run. If there are several, run Step 0 for each and add up the results. |
| `[ADMIN_PROJECT]` | Only for reservations: the project that owns the reservations and commitments. If unknown, it is the part of `reservation_id` in JOBS before the colon. |
| `[LABEL_KEY]` | The job label that names the feature |
| `[MAX_P95_MS]` | Slowest p95 we accept for a user query, in milliseconds |
| `[MAX_DATA_AGE]` | Oldest data we accept, in minutes |
| `[CLICKHOUSE]` | Cloud or self-hosted, version, size, and prices for compute, storage and data transfer |
| `[TEST_BUDGET]` | Maximum spend for testing one feature |
| `[DAY_RATE]` | Cost of one engineer day |
| `[MAX_PAYBACK]` | Longest payback time we accept, in months |

**If an input is missing, ask the user before you start.**

## Definitions

- **Feature:** all jobs with the same `[LABEL_KEY]` value. Jobs without that label belong to the user or service account that ran them.
- **User query:** a SELECT that a person or an application waits for.
- **Build job:** a job that writes a table the feature uses.
- **Data age:** the time between a row arriving in the source system and being visible in ClickHouse.
- **Net saving:** the BigQuery cost per month we stop paying, minus the increase in our total ClickHouse bill per month.
- **Payback:** one-off cost (backfill, parallel running, engineer days × `[DAY_RATE]`) divided by net saving per month.
- **Commitment:** slots we agreed to pay for until a fixed date, whether we use them or not.

## Rules

1. **Priority**, if two things conflict: correct results → `[MAX_P95_MS]` and `[MAX_DATA_AGE]` → net saving → effort.
2. Label every number **MEASURED**, **CALCULATED** (measured values × list prices) or **ESTIMATED**. Never base a verdict on an ESTIMATED number.
3. **Never change or delete anything in BigQuery.** Give the user the exact steps and they will do it.
4. Where a step says **APPROVAL**, stop and wait until the user writes "approved". Also stop before any action that would exceed `[TEST_BUDGET]`.
5. Dry-run every BigQuery query first and show the bytes it will process. If on-demand, also set maximum bytes billed.
6. Look up ClickHouse features, defaults and limits in the docs for our version. Don't rely on memory.
7. If anything here is unclear, or you lack access or data, ask. Don't guess.

---

## Access check (before Step 0)

Run each test below. Access counts as given only if the test works. Show the user a table: **access | needed from step | works yes/no | exact command to grant it if missing**. The user grants it, you never do. Ask for nothing beyond this list, and **never ask the user to paste a password or key into the chat.**

### BigQuery

| | Access | Role | Test | From |
|---|---|---|---|---|
| a | Run queries | BigQuery Job User on `[PROJECT]`, and on `[ADMIN_PROJECT]` for reservations | `SELECT 1` | Step 0 |
| b | See everyone's jobs | BigQuery Resource Viewer on `[PROJECT]` | Read one row from `INFORMATION_SCHEMA.JOBS` | Step 0 |
| c | Reservations only: see reservations and commitments | BigQuery Resource Viewer on `[ADMIN_PROJECT]` | Read `INFORMATION_SCHEMA.RESERVATIONS` and `INFORMATION_SCHEMA.CAPACITY_COMMITMENTS` there | Step 0 |
| d | See table sizes | BigQuery Metadata Viewer on `[PROJECT]` | Read one row from `INFORMATION_SCHEMA.TABLE_STORAGE` | Step 0 |
| e | Read the data | BigQuery Data Viewer, only on the datasets the feature uses | Dry run of one of its queries | Step 1 |
| f | Row-/column-level security | — | Ask the user whether any of the feature's tables use it | Step 1 |

- **c:** if both views are empty, ask whether `[ADMIN_PROJECT]` and `[REGION]` are right before concluding that there are none.
- **f:** if so, you may see only part of the data without an error, and every comparison would be wrong. **Stop until the user has solved it.**

### ClickHouse

Use a user of its own, **never the default or an admin user**.

| | Access | Privileges | Test | From |
|---|---|---|---|---|
| g | Work in one test database | SELECT, INSERT, TRUNCATE, CREATE TABLE, CREATE VIEW, DROP TABLE, DROP VIEW, ALTER TABLE on that database only | Create a small table, add a row, read it, drop the table | Step 2 |
| h | Read the query log | SELECT on `system.query_log` and `system.parts` | Read one row from each, and from the query log of all replicas if there is more than one | Step 3 |
| i | Clear caches | `SYSTEM DROP CACHE` | `CHECK GRANT SYSTEM DROP CACHE ON *.*` | Step 3 |
| j | Read the files to load | Privilege to read from S3 or GCS, plus read access to the bucket | Read one row from a test file | Step 2 |

- **i:** if you can't have it, skip the cold-cache number. It doesn't count for the verdict.

### Moving the data (after the APPROVAL in Step 2)

- **k.** The account that exports from BigQuery needs BigQuery Data Viewer on the datasets, BigQuery Job User on `[PROJECT]`, and write access to one bucket.
- **l.** Creating a ClickPipe is done by the user, in ClickHouse Cloud.

**Bills:** the user provides the BigQuery and ClickHouse bills. You don't need billing access.

**Don't start a step while access it needs is missing.**

---

## Step 0: Rank the features

1. Split the last 30 days of BigQuery compute by feature with [`queries/step0-cost-by-feature.sql`](queries/step0-cost-by-feature.sql).

2. **Check the total.**
   - *On-demand:* `tib_billed` × price, minus the free tier, must be within 5% of the compute cost on the bill for the same days. If not, stop and tell the user.
   - *Reservation:* billed slot-hours are higher than used slot-hours, so split the actual compute bill by `pct_of_cost`.
   - *Both:* if some jobs have a `reservation_id` and others don't, the project uses both pricing models. Run the query once for each group, with the matching `[COST_COLUMN]`, and add up the results in money.

3. **Reservations only: read what we are committed to pay** with [`queries/step0-commitments.sql`](queries/step0-commitments.sql). The end date is only in `CAPACITY_COMMITMENT_CHANGES`, so the query uses both views.
   - If an end date is empty or in the past, ask the user to look it up in the console.
   - Read baseline (`slot_capacity`) and `autoscale.max_slots` per reservation from `INFORMATION_SCHEMA.RESERVATIONS`.
   - > ⚠️ Put every commitment that renews by itself (`renewal_plan` is not `NONE`) and ends within 6 months **at the top of your answer**, with its end date. If the renewal plan isn't changed before that date, we are committed again and the saving is lost for that period.

4. **Take the features that together make up 90% of the cost.** For each, work out the BigQuery cost we would stop paying:
   - *On-demand:* the bytes billed for all its jobs.
   - *Reservation, autoscaled slots:* we stop paying for these right away. For each minute, take the smaller of the slots the feature used (`JOBS_TIMELINE`) and the autoscaled slots billed (`RESERVATIONS_TIMELINE`), and add them up. This is an upper limit. The real bill at the end decides.
   - *Reservation, baseline slots not covered by a commitment:* from the day the user lowers the baseline. Count only the slots the user confirms.
   - *Reservation, committed slots:* we pay for them until `commitment_end_time`, used or not, and can't cancel earlier. Count 0 until that date. After it, count only the slots the user confirms won't be renewed.
   - *Tables and their build jobs:* only if nothing else has read them in the last 180 days. Check `referenced_tables`. JOBS only shows queries run in this project, so ask the user about other projects, exports and tools. If several features read a table, count its cost only for the last of them to move.

5. **Estimate the ClickHouse cost.** Show the cost of the smallest service that can run on its own line. For each feature, show what it adds in compute, storage, ingestion and data transfer. Write down every assumption.

6. **Rank the features** by estimated net saving over the next 12 months, highest first, leaving out the cost of the smallest service. Use 12 months because a commitment can delay the saving. For each feature, also show the net saving per month now and after each commitment ends. Show a running total that starts at minus that cost. Features that would save nothing stay on BigQuery.

> **🛑 APPROVAL:** the ranking and the first feature.

---

## Step 1: Querying data

1. **Find the key queries.** Set `[FEATURE]` to the approved feature and run [`queries/step1-key-queries.sql`](queries/step1-key-queries.sql). A query is a key query if **at least one** of these is true:
   - it is among the most expensive queries that together make up 90% of the feature's cost
   - its average queue time (`start_time - creation_time`) is above the average of all interactive queries in the project
   - its p95 wait (`end_time - creation_time`) is above `[MAX_P95_MS]`

   Then:
   - Show which of the three reasons applies to each query (the last three columns).
   - A row with an empty `query_hash` can hold several different queries. Look at those one by one.
   - If `tib_billed` is empty because of row-level security, use `total_slot_ms` as `[COST_COLUMN]`.

2. **List all other queries** of the feature from the last 180 days, including cache hits. They don't shape the design, but they must move too.

3. **Measure peak concurrency:** the highest number of the feature's user queries that were open (created but not finished) at the same moment in the last 30 days, including cache hits.

4. **List the columns** the feature's queries use. Only these columns move. Over the full period the queries read, measure:
   - for every column: the number of NULLs, and for numbers and dates also the minimum and maximum
   - for every filter column and every string column: distinct values with `APPROX_COUNT_DISTINCT`, without sampling
   - for every filter column: the share of the feature's cost from queries that filter on it

5. **Design the ClickHouse tables:**

   | Topic | Rule |
   |---|---|
   | ORDER BY, design A | Take the filter columns with the highest cost share, 5 at most, and sort them from fewest to most distinct values. For a time column, use the largest unit that still matches the filters: day, hour, or the exact time. |
   | ORDER BY, design B | The same columns, but the one with the highest cost share comes first. |
   | Why both | A filter that skips the first key column still works well if that column has few distinct values, and badly if it has many. Step 3 decides. Existing columns can't be reordered in the key later without rebuilding the table. |
   | Strings | `LowCardinality(String)` below 10,000 distinct values, otherwise `String`. |
   | Integers | The smallest type that holds 10× the current minimum and maximum. Keep IDs at 64 bits. |
   | NUMERIC / BIGNUMERIC | `Decimal` with the same number of decimals. |
   | TIMESTAMP | `DateTime64(6, 'UTC')` |
   | DATE | `Date` if every value is between 1970 and 2148, otherwise `Date32`. |
   | NULLs | No NULLs → not `Nullable`. Has NULLs → `Nullable`, unless you can show that no query result changes. Key columns can't be `Nullable` by default, so replace NULL there with a value that never occurs, and adjust the queries. |
   | Engine | `MergeTree` if rows are only added. `ReplacingMergeTree` if rows are updated, and then read it with `FINAL`. |
   | Partitions | None, unless we delete or replace data by period. Then one partition per period, 1,000 at most. |
   | STRUCT / ARRAY | STRUCT: one column per field. ARRAY: keep as an array, unless a query filters or joins on its elements. Then use a separate table. |
   | Joins | Keep them. Remove one only as a fix in Step 3. |
   | Materialized views | None in the first design. Add one only as a fix in Step 3. |

6. **Rewrite all the feature's queries.** These behave differently in ClickHouse by default, so check each one in every query:

   | Behaviour | ClickHouse default | BigQuery | Action |
   |---|---|---|---|
   | Outer joins | Fill missing values with `0` or `''` | NULL | Set `join_use_nulls = 1` |
   | SUM / MIN / MAX over no rows | `0` for non-Nullable numbers | NULL | Check |
   | `x / 0` | `inf` or `nan` for integers and floats | Error | Check |
   | Integer overflow | Wraps around | Error | Check |
   | ORDER BY with NULLs | NULLs last | NULLs first in ascending order | Check |
   | Day of week | `toDayOfWeek` returns 1 for Monday | `DAYOFWEEK` returns 1 for Sunday | Check |
   | Decimal division | Keeps the decimals of the first number and cuts the rest (`20.00 / 3.00 = 6.66`) | — | Convert the first number to more decimals before dividing |
   | Date truncation | Time zone of the column or server | UTC unless the query names a time zone | Check |

> **🛑 APPROVAL:** the list of queries, designs A and B, and the rewritten queries.

---

## Step 2: Storing data

1. For each source table, measure rows added, updated and deleted per day, and how late rows arrive.

2. **Compare loading options:** ClickPipes (ClickHouse Cloud only), scheduled export to GCS or S3 and load from there, querying Iceberg tables in place, and writing from the source system straight to ClickHouse. For each, state:
   - the data age it can reach
   - cost per month, including BigQuery export queries and data transfer
   - whether it handles updates and deletes
   - whether it is generally available or in preview
   - what happens when a load fails

3. **Drop** every option that can't meet `[MAX_DATA_AGE]`, can't handle the changes measured in point 1, or is in preview. **Recommend the cheapest one left.** If two are within 10% of each other, take the one with fewer parts to run.

4. Describe the backfill, the ongoing load, and how to repeat a failed load without creating duplicates.

> **🛑 APPROVAL:** the loading method and the cost of the test.

5. **Load the test data** into designs A and B: every full day, up to yesterday, that the feature's user queries look back on. Then start the ongoing load.

6. **Compare the loaded days with BigQuery:** rows per day, NULLs per column, minimum and maximum per column, the sum of every number column, and exact distinct counts of the IDs. **Any difference must be fixed before Step 3.**

---

## Step 3: Benchmark

1. **Parameters.** Choose 5 sets of real parameters per query from the last 30 days: the most common one, the one that read the most data, and 3 random ones. If a query ran with fewer, use them all. Replace "now" and "today" with fixed times inside the loaded days.

2. **Correct results.** Run every query of the feature once per parameter set in both systems, with the BigQuery result cache off. All must match:
   - same number of rows and the same values, in the same order if the query has an ORDER BY
   - integers, strings, dates and booleans: identical
   - decimals: identical after rounding to the decimals the feature shows
   - floats: relative difference of at most 0.000001
   - approximate functions: use the exact version in both systems for this test
   - queries that can return different rows each time (LIMIT without a full ORDER BY, `ANY_VALUE`): make the order complete in both systems for this test

3. **Speed.** Test designs A and B with the ongoing load running, `use_query_cache = 0` and `use_query_condition_cache = 0`:
   - Run all user queries together, in proportion to how often they really run, at the peak concurrency from Step 1, until each has run at least 100 times. Measure from sending the query to receiving the last row.
   - **The p95 of every user query must be at or below `[MAX_P95_MS]`.** This is the only speed number that counts for the verdict.
   - For information only, show the BigQuery p95 from Step 1 next to it, and the first run after clearing the ClickHouse caches.

4. **Data age.** Measure it for 24 hours with the ongoing load running. The highest value must be at or below `[MAX_DATA_AGE]`.

5. **Fixes.** If a test fails, or you see a way to make ClickHouse cheaper, look at `EXPLAIN indexes = 1` and at `read_rows` and `memory_usage` in `system.query_log` on all replicas. Change one thing, then repeat tests 2, 3 and 4. **Do this 3 times at most.** Allowed fixes: ORDER BY, a projection, removing a join, a materialized view (with backfill, because it only processes new inserts), or the service size.

6. **Keep the design** that passes all tests at the lowest ClickHouse cost.

7. **Net saving.** Calculate it for that design:
   - BigQuery cost we stop paying, by the rules in Step 0 point 4, per month now and after each commitment ends
   - minus the increase in the total ClickHouse bill: compute at the size that passed, for every hour the service has to run, plus storage, backups, ingestion and data transfer

   The first feature also carries the cost of the smallest service, so its net saving can be negative. Also calculate the payback.

---

## Verdict (exactly one)

| Verdict | When |
|---|---|
| **MIGRATE** | Tests 2, 3 and 4 pass for every query, net saving is above 0 now, and payback is at most `[MAX_PAYBACK]`. |
| **HOLD UNTIL `[DATE]`** | The tests pass, but net saving is above 0 only after a commitment ends. Give the date, and the last day to change its renewal plan. Plan the switch so the feature is off BigQuery by the end date. The payback starts on that date and must be at most `[MAX_PAYBACK]`. |
| **HOLD FOR `[FEATURES]`** | The tests pass, but net saving or payback only works together with other features. Name them. Nothing is switched until their combined calculated net saving is above 0 and their combined payback is at most `[MAX_PAYBACK]`. From then on, their verdict is MIGRATE. |
| **STAY ON BIGQUERY** | Everything else, including a feature that is faster but not cheaper. |

Nothing passes "almost" or "mostly". **One failed query means the test failed.**

> **🛑 APPROVAL:** the verdict.

---

## Switching (only after MIGRATE or HOLD UNTIL is approved)

Write the exact steps for the user:

1. Backfill the full history and repeat the comparison from Step 2 point 6.
2. Run both systems in parallel for 14 days and compare all results daily. **Any difference restarts the 14 days.**
3. Switch the feature to ClickHouse. Keep the BigQuery side running for 7 more days so we can switch back.
4. Turn off the feature's BigQuery jobs, delete the tables nothing else reads, lower the baseline and maximum slots, and set the renewal plan of commitments we no longer need to `NONE`. **The saving starts here.**

## A feature is done only when all of these are true

- [ ] The verdict was MIGRATE, or a HOLD whose condition is now met, and the user approved it.
- [ ] 14 days in parallel without a single difference.
- [ ] The Step 0 query shows no BigQuery jobs for this feature.
- [ ] Tables that nothing else reads are deleted, and slots we no longer need are no longer billed.
- [ ] One full calendar month after that, the net saving is confirmed with the real BigQuery and ClickHouse bills and is above 0. For HOLD FOR features, the combined saving of the group counts.

If one box is not ticked, the feature is **NOT DONE**. Say which one and what is missing.

## After each feature

Update this table and add up the confirmed savings:

| Feature | Verdict | Estimated net saving | Calculated net saving | Confirmed on bill | Done |
|---|---|---|---|---|---|

Then repeat Step 0 for the remaining features and propose the next one. Once a feature has moved, the cost of the smallest service is already paid, so don't count it again.

## Stop when

- the confirmed net savings reach `[SAVING_PERCENT]`% of `[CURRENT_BILL]`, or
- no remaining feature has an estimated net saving above 0 and a payback of at most `[MAX_PAYBACK]`.

---

**Start with the inputs, then the access check, then Step 0.**
