# BigQuery to ClickHouse: migrate by savings

A prompt for AI coding agents that helps you cut your BigQuery bill by moving features to ClickHouse one at a time, starting with the one that saves the most.

A feature only moves if your total bill, BigQuery plus ClickHouse, goes down. If it's faster but not cheaper, it stays on BigQuery.

How it works

Access check: the agent tests every permission it needs before it starts.

Step 0: rank: split the BigQuery bill by feature, read your slot commitments and rank features by net saving.

Step 1: query: find the queries that drive the cost and design the ClickHouse tables around them.

Step 2: store: choose how the data gets to ClickHouse and stays fresh.

Step 3: benchmark: check that the results match, then measure speed, data age and net saving.

Verdict: migrate, hold or stay on BigQuery. Then repeat with the next feature.

How to use it

Open prompt.md and copy the prompt.

Fill in the inputs at the top.
Paste it into an agent that can run queries on BigQuery and on a ClickHouse dev service.
Grant only the access it lists as missing. Never paste passwords or keys into the chat.

Start with one small feature. The agent is told to stop for your approval before it creates tables, loads data or spends more than your test budget, and never to change BigQuery. Enforce that with read-only BigQuery roles too, and don't rely on the prompt alone.

What you need
BigQuery roles: Job User, Resource Viewer, Metadata Viewer, and Data Viewer on the datasets of the feature
A ClickHouse dev service with a separate user and a test database
Your current BigQuery and ClickHouse prices and bills
