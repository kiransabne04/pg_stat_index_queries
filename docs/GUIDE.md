# User guide

What this repository gives you, how to use it for the questions it answers, and where its answers stop being reliable. For install steps see [INSTALL.md](INSTALL.md); for internals see [ARCHITECTURE.md](ARCHITECTURE.md).

## The problem it solves

PostgreSQL tells you how many times an index was scanned (`idx_scan`) and, since PG 16, when it was last used (`last_idx_scan`). It never tells you **which queries** used it. The usual tools don't either:

| Tool | Gives you | Missing |
|---|---|---|
| `pg_stat_user_indexes` | Scan count, last scan time | Which queries |
| pg_stat_statements | Per-query statistics | Which indexes |
| pg_qualstats | Predicates in WHERE clauses | The index the planner actually chose |
| pg_stat_plans | Plan text per query | A per-index view; you'd grep plan text |
| HypoPG | Hypothetical and hidden indexes | Who uses an index today |

So teams:

- drop an "unused" index that a replica, a month-end job or one important endpoint needed, and find out in production;
- keep duplicate and overlapping indexes forever because nobody can prove who uses them, paying for it in write throughput, memory and storage;
- change indexes in migrations and upgrades without knowing what depends on them.

This repository answers "which queries use this index", and builds on it:

- **Role:** why an index can't be dropped even when unused (primary key, unique, foreign-key target, replica identity, ...).
- **Statistics:** whether the index fits the data (table size, distinct values, skew, NULLs, stale statistics).
- **Column usage:** which index columns queries actually search on.
- **Sole path:** for which queries the index is the only one they used on that table.
- **Drop impact:** the estimated cost and plan change for each dependent query if the index were gone.

## Two extensions

| | `pg_stat_index_queries` (native, C) | `pg_index_deps` (SQL edition) |
|---|---|---|
| Runs on | Self-hosted PostgreSQL 15–19 | Anywhere, including Amazon RDS and Aurora; drop impact needs PG 16+ and HypoPG |
| How it knows | Executor hooks walk every executed plan | Reads index names from captured plan text (`aurora_stat_plans` on Aurora, `pg_stat_plans` self-hosted) |
| Accuracy | Exact; separates planned from executed | Approximate: calls per captured plan that names the index |
| Object names | `pg_index_*` in the extension's schema | `index_deps.*` |

`index_deps.index_drop_impact()` uses the native extension's exact dependents when both are installed.

### How the native extension records

1. At the end of each statement (ExecutorEnd) it walks the plan tree and, for every Index Scan, Index Only Scan and Bitmap Index Scan, records (database, index, queryid, toplevel). An index counts as **planned** when it is in the plan and **executed** when its scan started.
2. Since 0.8 it also records which index columns the scan searched on (`indexqual`) and ordered by through the index operator (`indexorderby`, e.g. KNN).
3. Each session counts in its own memory and moves the counts to shared memory about once a second (`flush_interval`) and when it disconnects.
4. A clean shutdown saves the counters to `pg_stat/pg_stat_index_queries.stat`; they are reloaded at start. A crash loses them.
5. When the table of (index, query) pairs is full, the least recently seen pair is evicted and `dealloc` goes up.

## Install, in short

Native, self-hosted:

```
# postgresql.conf, then restart
shared_preload_libraries = 'pg_stat_index_queries,pg_stat_statements'
compute_query_id = on
```

```sql
CREATE EXTENSION pg_stat_index_queries;
CREATE EXTENSION pg_stat_statements;   -- optional: query text and timing
```

Install it on **every replica** as well: each instance records only its own queries.

SQL edition (RDS, Aurora, anywhere):

```sql
-- Aurora: set aurora_compute_plan_id = on in the parameter group first.
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS hypopg;          -- for the drop-impact check
\i sql_edition/install.sql                        -- or install_pg_tle.sql
```

## Use cases

Examples use the native names; the SQL edition has the same objects under `index_deps.` (see [Objects](#objects)).

### 1. Can I drop this index?

Start with one verdict per index:

```sql
SELECT indexname, index_role, drop_blocker, queries, calls_executed, last_seen,
       tracked_since, idx_scan, last_idx_scan, verdict, hints
  FROM pg_index_usage
 WHERE tablename = 'orders'
 ORDER BY verdict;
```

The `verdict` says one of:

- `used by N queries`;
- `no recorded use since ...: drop candidate`;
- `no recorded use since ..., but <blocker>` (it enforces a primary key, is referenced by a foreign key, ...);
- `invalid` (for example a failed `CREATE INDEX CONCURRENTLY`);
- `unknown` (tracking was incomplete, or PostgreSQL counted a scan with no recorded query).

On PostgreSQL 16 and later, the native edition compares `last_idx_scan` with `tracked_since`. On PostgreSQL 15, `last_idx_scan` is null and any positive `idx_scan` makes the verdict unknown, even if the scans predate tracking. The SQL edition uses any positive count when a plan source is available because it has no matching tracking window. Both editions include scans from all leaf indexes of a partitioned index and leave indexes with this evidence out of the no-dependents lists. PostgreSQL's planner can scan indexes for range estimates, so a scan by itself cannot identify a dependent query.

Always read `tracked_since`. A few days of tracking prove nothing about a monthly report. Cover a full business cycle, including month-end, on every instance.

### 2. Which queries depend on this index?

```sql
SELECT d.queryid, d.calls_executed, d.last_seen, d.cond_columns, s.query
  FROM pg_index_dependents d
  LEFT JOIN pg_stat_statements s ON s.queryid = d.queryid AND s.toplevel = d.toplevel
 WHERE d.indexname = 'orders_customer_id_idx';
```

### 3. Which queries have no other index to fall back on? (0.9)

```sql
SELECT indexname, queryid, calls_executed, other_indexes, risk
  FROM pg_index_sole_path
 WHERE indexname = 'orders_customer_id_idx'
 ORDER BY risk, calls_executed DESC;
```

| risk | Meaning |
|---|---|
| `high` | The only index on that table the query executed with: dropping it changes that query's plan |
| `medium` | The query also executed with the indexes in `other_indexes` on that table; it may fall back to one of them |
| `low` | Planned, never executed |

### 4. How much worse would those queries get? (SQL edition, PG 16+, HypoPG)

```sql
SELECT queryid, calls, cost_with, cost_without, cost_ratio, plan_changed, note, drop_blocker
  FROM index_deps.index_drop_impact('public.orders_customer_id_idx');
```

It hides the index **for your session only** (HypoPG), re-plans each dependent query with `EXPLAIN (GENERIC_PLAN)` and compares the costs. It never executes a query and never drops anything. It works in read-only transactions, including Aurora readers. `p_timeout_ms` limits the whole call.

Planning a query runs IMMUTABLE functions in it that have constant arguments, with your privileges. So queries recorded only by roles that don't have your privileges (typically the application's role when you run this as a superuser) are skipped, and `note` names the role (0.8). To check them, connect as that role and run it again, or pass `p_trust_other_roles => true` if you trust every role that ran them.

### 5. Is this composite index wider than it needs to be? (0.8)

```sql
SELECT indexname, key_position, column_expr, queries, queries_searched, queries_ordered, note
  FROM pg_index_column_usage
 WHERE indexname = 'orders_cust_status_created_idx';
```

Example: on an index on (customer_id, status, created_at) that no query searches on by `created_at`, the note says the column is not searched on by any recorded query: unless it is needed for ORDER BY or index-only scans, an index without it may do.

### 6. Does the index fit the data? (0.7)

```sql
SELECT pg_index_hints('orders_status_idx');

SELECT indexname, table_rows_est, index_to_table_pct, hot_update_pct, stats_stale, small_table
  FROM pg_index_table_stats
 WHERE tablename = 'orders';

SELECT indexname, key_position, column_expr, n_distinct, distinct_est, null_frac,
       top_value_freq, skewed, correlation
  FROM pg_index_column_stats
 WHERE tablename = 'orders';
```

The hints flag:

- a tiny table (a sequential scan wins anyway);
- statistics that are stale, or a table never analyzed;
- few distinct values;
- a skewed leading column (the index helps only the rare values);
- a mostly NULL column (a partial index would be smaller);
- a multicolumn index without `CREATE STATISTICS`;
- write cost without reads.

These views read catalogs and statistics only: they never run ANALYZE or read table data.

### 7. Why is this query slow, and which indexes does it use?

```sql
SELECT indexname, other_indexes, calls, mean_exec_ms, rows_per_call, cache_hit_pct, query
  FROM pg_index_query_stats
 WHERE tablename = 'orders'
 ORDER BY total_exec_ms DESC;
```

### 8. Duplicate or overlapping indexes

Compare `pg_index_dependents` for two indexes on the same table. Index A is the candidate to drop when:

- every query that uses A also uses B; and
- `pg_index_sole_path` never lists A as `high`.

Confirm with `index_drop_impact` before dropping it.

### 9. Before a migration or an upgrade

Save `pg_index_dependents`, joined to pg_stat_statements for the query text, before you change indexes. After the change, call `pg_stat_index_queries_reset()`, let the workload run, and compare.

### 10. Partitioned tables

The per-index views (`pg_index_usage`, `pg_index_no_dependents`, `pg_index_column_usage`, `pg_index_sole_path`) fold partition indexes into the partitioned (parent) index, because that is what you drop. `pg_index_dependents_rollup` adds `partitions_used` and `partition_scans_executed`.

### 11. Is the tracker itself trustworthy right now?

```sql
SELECT entries, dealloc, stats_reset FROM pg_stat_index_queries_info;
SELECT pg_stat_index_queries_sampled();
```

If `dealloc > 0`, raise `pg_stat_index_queries.max` (restart needed) and reset. Until then, "no recorded use" means "unknown". The same goes for `pg_stat_index_queries_sampled()` = true: some statements were not recorded, because of `sample_rate` < 1 or (native 0.10.2+) because the backend ran out of memory while recording one, or a rebuilt index may have lost its history in a two-phase commit; `pg_index_usage` then says "unknown" instead of "no recorded use".

## Settings (native)

| Setting | Default | Notes |
|---|---|---|
| `pg_stat_index_queries.max` | 10000 | Tracked (index, query) pairs. Restart to change. Least recently seen evicted when full |
| `pg_stat_index_queries.track` | `top` | `top`, `all` (include statements inside functions), `none` |
| `pg_stat_index_queries.track_catalog` | off | Also track system catalog indexes |
| `pg_stat_index_queries.save` | on | Keep counters across restarts |
| `pg_stat_index_queries.save_interval` | 300s | Also save every this often (when they changed), so a crash loses at most this much. `0` = only at clean shutdown (a crash then loses everything). The saver process takes one `max_worker_processes` slot |
| `pg_stat_index_queries.flush_interval` | 1s | Each session counts in its own memory and moves the counts to shared memory this often (and when it disconnects). Other sessions see them up to this late; a session always sees its own. `0` = after every statement (0.5 behaviour, slower) |
| `pg_stat_index_queries.sample_rate` | 1.0 | Fraction of statements recorded; counts are scaled up. Below 1, counts are estimates and `pg_index_usage` reports unused indexes as "unknown" (a rarely used index can be missed) |

## Objects

### Native extension

| Object | What it gives you |
|---|---|
| `pg_stat_index_queries` | Raw counters: dbid, indexrelid, queryid, toplevel, calls_executed, calls_planned, first_seen, last_seen, and (0.8) `cond_columns` / `order_columns` (index column numbers the query searched on / ordered by through the index, e.g. KNN; from scans that ran) and `columns_complete` (false for counts loaded from a pre-0.8 stats file) |
| `pg_index_dependents` | Same, with schema, table and index names, current database, `index_role`, and `cond_columns` / `order_columns` as column names or expressions |
| `pg_index_column_usage` | One row per key column of each index (partitions folded into the parent): queries using the index, queries and calls that searched on this column, queries that ordered by it, queries whose columns are unknown (recorded before 0.8), and a `note` for a column no recorded query searched on (a shorter index may do, unless it serves ORDER BY or index-only scans). Plain ordered scans and index-only coverage don't name columns |
| `pg_index_sole_path` | (0.9) One row per (index, query), partitions folded into the parent: calls_executed, last_seen, `other_indexes` (other indexes on the same table the query executed with) and `risk`: `high` = the only index on its table the query executed with, so dropping it changes that query's plan; `medium` = the query also used other indexes on that table; `low` = planned, never executed. Recorded use only: an index the query never used can still be its fallback |
| `pg_index_usage` | One row per index (partitions folded into the parent): `index_role`, `index_notes`, `drop_blocker`, queries and calls since `tracked_since`, and a `verdict` (used / drop candidate / no use but needed, e.g. enforces a primary key / invalid / unknown), built-in scan counts and timestamps, and hints |
| `pg_index_role(index)` | What an index is for besides speed: `index_role` (primary key, unique constraint, exclusion constraint, unique index, index), `index_notes` (referenced by foreign keys, replica identity, clustered, invalid, partial, expression, partition) and `drop_blocker` (why DROP INDEX fails or changes behaviour) |
| `pg_index_table_stats` | Table-level context per index (from the statistics PostgreSQL already keeps; never reads table data): `table_rows_est` (NULL if never analyzed), pages and bytes, `index_bytes` and `index_to_table_pct`, live/dead rows, inserts/updates/deletes and `hot_update_pct`, seq and index scans, `last_idx_scan` (PG 16+), `last_analyzed`, `n_mod_since_analyze`, `stats_stale` (never analyzed, or more than 50 + 10% of rows changed since), `small_table` (< 1,000 rows or < 8 pages), `extended_stats` on the index's columns. Partitioned tables are summed over their leaf partitions |
| `pg_index_column_stats` | One row per index key column (INCLUDE columns left out) from `pg_stats`: `null_frac`, `avg_width`, `n_distinct` and `distinct_est` (absolute), `rows_per_value_est`, `equality_selectivity_est`, top 5 most common values and frequencies, `mcv_total_freq`, `top_value_freq`, `skewed`, `histogram_buckets`, `correlation`. Expression columns use the statistics ANALYZE keeps for the index. `has_stats = false` when the column was never analyzed or the caller can't SELECT it. All values are estimates from the ANALYZE sample |
| `pg_index_hints(index)` | Plain-language hints from the two views: tiny table, never analyzed or stale statistics, few distinct values, skewed leading column (helps rare values only), mostly NULL (a partial index would be smaller), multicolumn without extended statistics, write cost without reads |
| `pg_index_dependents_rollup` | Partition indexes rolled up to the partitioned (parent) index |
| `pg_index_query_stats` | For debugging: each (index, query) with the index definition, size, unique/partial flags, `index_role` and `index_notes`, calls through the index and `pct_calls_using_index`, `other_indexes` the query used, and the query's pg_stat_statements stats (calls, total/mean/min/max exec ms, plans and plan ms, rows and rows per call, shared buffers hit/read/dirtied/written, `cache_hit_pct`, temp blocks, I/O ms, WAL bytes, roles, query text). Stats summed over roles; NULL when pg_stat_statements no longer has the query. Needs pg_stat_statements when queried, not to install |
| `pg_index_no_dependents` | User indexes with neither recorded use nor built-in scan evidence in the tracking window. Excludes primary, unique and constraint indexes. Partitioned indexes show one row per parent and include the whole tree |
| `pg_stat_index_queries_info` | Entries, evictions (`dealloc`), `stats_reset` |
| `pg_stat_index_queries_reset()` | Clear counters (superuser by default) |

### SQL edition (`index_deps` schema)

| Object | What it gives you |
|---|---|
| `plan_index_usage` | Every index reference found in captured plans |
| `index_dependents` | Per index and query: plans, calls, scan types, `ambiguous` flag, `index_role` |
| `index_usage` | One row per index: role, notes, `drop_blocker`, queries and calls from captured plans, and a `verdict` (like the native `pg_index_usage`; `unknown` when built-in scans are missing from the captured plans, when there is no plan source or when plans name a missing index), built-in scan counts and timestamps, and hints |
| `index_role(index)` | Same as the native `pg_index_role` |
| `index_table_stats` | Same as the native `pg_index_table_stats` |
| `index_column_stats` | Same as the native `pg_index_column_stats` |
| `index_hints(index)` | Same as the native `pg_index_hints` |
| `unresolved_plan_indexes` | Index names in captured plans that no longer exist (renamed or dropped) |
| `index_query_stats` | Same as the native `pg_index_query_stats`, with `index_plans`, `index_calls`, `scan_types`, `ambiguous` and `source` from the captured plans (stats also summed over top-level and nested) |
| `index_no_dependents` | Indexes with no captured plan reference and no built-in scans. Leaves out tables whose plans name a missing index. Empty when there is no plan source |
| `index_drop_impact(index)` | Cost and plan change per dependent query if the index were gone, plus `drop_blocker` and a count of omitted utility statements. Works in read-only transactions (Aurora readers); `p_timeout_ms` is a time budget for the whole call. `note` warns when the table's statistics are stale or missing (0.6), since the estimates rest on them. Queries recorded only by roles without your privileges are skipped unless `p_trust_other_roles => true` (0.8): planning runs functions in the query text with your privileges |
| `config` | `plan_source`: auto, aurora_stat_plans, pg_stat_plans, none |

## Edge cases it handles

- **Planned vs executed.** A scan in a plan branch that never ran (an init plan, a prepared statement whose condition is false) counts as `calls_planned` with `calls_executed = 0`. "Unused" decisions use executed calls only, and `pg_index_sole_path` shows planned-only rows as `low`.
- **Nested statements** (inside functions, DO, CALL, EXPLAIN ANALYZE, CREATE TABLE AS) are recorded with `toplevel = false`, and only with `track = all`. EXECUTE and PREPARE count as top level, as in pg_stat_statements.
- **Constraint indexes.** Primary keys, unique and exclusion constraints, foreign-key targets, replica identity and clustered indexes get a `drop_blocker` and are never drop candidates.
- **Invalid indexes** are reported as invalid, not unused.
- **Foreign-key indexes** (0.10). An index on a child table's foreign-key columns serves the checks PostgreSQL runs on every delete or key update of the parent. Those checks are nested statements, not recorded with `track = top`, so such an index gets a `drop_blocker` ("foreign-key checks use it") and is never a drop candidate.
- **Cursors** (native, 0.10). Queries run through `DECLARE` / `FETCH` / `CLOSE` (psycopg named cursors, Django `.iterator()`) are recorded, at top level, under the same query ID as the plain query.
- **Plain EXPLAIN** (no ANALYZE) is not a use and isn't recorded; EXPLAIN ANALYZE is recorded as nested.
- **REINDEX CONCURRENTLY** (native, 0.10): the rebuilt index keeps its history and column sets under its new OID. Plain REINDEX keeps the OID anyway.
- **Transactional index rebuilds.** `ALTER TABLE` moves the index history at commit. Rolling back the transaction or a savepoint leaves the original index's history in place. `PREPARE TRANSACTION` with a pending history move flags tracking as incomplete because a different session can commit the prepared transaction.
- **Partitions.** Partition indexes fold into the parent; attached partition indexes are never listed on their own, since they can't be dropped separately.
- **Upgrades.**
  - Counters saved by an older version are read after the upgrade.
  - Counts from before 0.8 have `columns_complete = false`, so column usage says "unknown" instead of "not searched". Upgrading the library to native 0.10.2 also marks all counts saved by 0.8–0.10.1 incomplete (those versions could lose the flag on restart); `pg_stat_index_queries_reset()` starts a complete record.
  - A new library works with not-yet-updated SQL objects until `ALTER EXTENSION ... UPDATE`.
- **Statistics.** Columns the caller can't SELECT show `has_stats = false`. Expression indexes use the statistics ANALYZE keeps for the index.
- **Drop impact (SQL edition).**
  - The index is unhidden on every path, including errors and cancellation. If you had already hidden it yourself (`hypopg_hide_index`), it is not compared ("skipped: the index is already hidden …") and stays hidden (SQL edition 0.10+; before, it was compared hidden in both plans and then unhidden).
  - Data-changing statements are listed as skipped by default. When there are no recorded dependents and candidates come from query text, utility statements such as DDL are counted in one summary row with a null `queryid`.
  - Statements that contain a query get their own row if pg_stat_statements has them and their text mentions the index's table, "not compared: contains a query that may use this index": `DECLARE CURSOR`, `COPY (query) TO`, `CREATE TABLE AS`, `SELECT INTO`, `CREATE` and `REFRESH MATERIALIZED VIEW`, `EXPLAIN`, `CALL` and `DO`. Check the query inside with `EXPLAIN`. A `CALL`, `DO` or `REFRESH` whose text doesn't name the table is not found. With the native extension as the source, `DECLARE CURSOR` gets no row of its own: a cursor's query is already recorded as a dependent.
  - A dependent whose text isn't in pg_stat_statements gets a row with its `queryid` and "not compared: query text not found". This happens for a query that only runs through a cursor, and after pg_stat_statements is reset or evicts the entry.
  - Rows that are not compared, and the summary row, don't count towards `p_max_queries`.
  - Queries that fail to plan are skipped cleanly.
  - Typed literals and `PREPARE` texts are rewritten so they can be EXPLAINed.
  - A hypothetical HypoPG index with the same definition gives a warning, because it would make the drop look free.
- **The same index name in two schemas** (SQL edition): both indexes are credited and the row is flagged `ambiguous`.

## Where the answers stop being reliable

1. **No query id, nothing recorded.** With `compute_query_id = off` and no pg_stat_statements loaded, every statement has query id 0 and is skipped. If the views stay empty, check this first.
2. **A crash loses recent counts.** Counters are saved every `save_interval` (default 5 minutes) and at clean shutdown, and reloaded after a crash, so a crash loses at most the last few minutes. `tracked_since` stays the same, so an index used only in those minutes can look unused. With `save_interval = 0`, a crash loses everything and `tracked_since` restarts.
3. **Evictions.** When `max` is too small, old pairs are dropped, and "unused" becomes "unknown". Watch `dealloc`.
4. **A short tracking window.** A query that runs monthly makes its index look unused until it has run. Only time fixes this.
5. **Replicas record separately.** No use on the primary says nothing about a replica. Check every instance.
6. **Recorded use is not every possible plan.** `high` means no other index was *used* by that query on that table. After a drop, the planner may choose an index it never chose before, or a sequential scan. Use `index_drop_impact` to estimate which.
7. **Drop impact is a cost estimate, not a latency.**
   - It uses generic plans.
   - A partial index whose predicate compares with a constant can return `unknown:` with `plan_changed` NULL. In that case, check the query with EXPLAIN and real values.
   - Stale statistics make the estimate unreliable; the `note` warns about it.
8. **The SQL edition sees only captured plans.**
   - Queries evicted from the plan source are invisible. `index_query_stats` shows no statistics for queries evicted from pg_stat_statements, and `index_drop_impact` lists them without comparing them.
   - With its default settings, pg_stat_plans captures no plan for a cursor's query or the query in `CREATE TABLE AS` (seen on PG 16–19). The native extension records cursors.
   - A renamed index loses its history, and its verdict is "unknown".
   - Plain RDS has no plan source. There is no dependents list there; `index_drop_impact` finds candidate queries by matching pg_stat_statements text.
9. **A recreated index is a new index.** DROP INDEX + CREATE INDEX gives it a new OID, and its history starts at zero. `REINDEX CONCURRENTLY` also gives a new OID, but since 0.10 the native extension moves the history to it; counts other sessions hadn't flushed yet (up to `flush_interval`) are lost, and a `REINDEX SCHEMA/DATABASE CONCURRENTLY` that fails part-way doesn't move the history of the tables it already finished. `ALTER TABLE … ALTER COLUMN TYPE` (and `SET EXPRESSION`, PG 17+) also rebuilds indexes under new OIDs; since 0.10.1 their history moves too, except when the statement also adds or drops an index or constraint, another session has the table locked at that moment, or the rebuilt definition prints differently (expression indexes after some type changes). Such an index shows no recorded use from before the ALTER even if it was used then: treat its history as starting at the ALTER.
    - **Two-phase commit doesn't move the history.** If you run such an `ALTER TABLE` and then `PREPARE TRANSACTION`, `COMMIT PREPARED` leaves the rebuilt index with no earlier history, because another session may run it. `ROLLBACK PREPARED` keeps the original index and its history.
    - From `PREPARE TRANSACTION` on, whichever way the transaction ends, `pg_stat_index_queries_sampled()` is true and every index in the cluster without recorded use gets the verdict "unknown". To clear it, finish the transaction, call `pg_stat_index_queries_reset()` and start a new tracking window.
10. **Column usage doesn't cover two cases.**
    - A plain ordered scan (ORDER BY on the index columns) and index-only coverage don't name columns. A column "not searched on" can still be needed for them.
    - Only key columns 1–32 are recorded.
11. **Before 0.10.1, more than 64 distinct indexes in one statement:** the extra indexes were not recorded for that statement. Since 0.10.1 every index is recorded (since 0.10.2, a statement whose index list can't grow because memory ran out is skipped instead, and flagged as sampled).
12. **Parallel queries** are recorded once, by the leader.
13. **Query statistics are per statement, not per index.** A query that uses three indexes shows the same timing on all three rows. `pct_calls_using_index` compares counters that are reset separately, so it can exceed 100.
14. **Sampling** (`sample_rate < 1`) makes counts estimates, and a rare query can be missed entirely.
15. **The native extension can't run on RDS or Aurora** (no custom C extensions). Use the SQL edition there.
16. **On PG 15 and 16, Bitmap Index Scans always count as executed**, because PostgreSQL builds their scan state at executor start. On PG 17+ a bitmap scan that never ran counts as planned only (since 0.10.1), except a parallel-aware one, which may have run only in workers and still counts as executed.
17. **Stale-statistics hints right after a bulk load.**
    - A session's insert/update counts reach PostgreSQL's shared statistics up to a second late.
    - So a load followed at once by ANALYZE in the same session can still show the loaded rows in `n_mod_since_analyze`, and `stats_stale = true`. `pg_stat_user_tables` shows the same.
    - Fix: run ANALYZE again, or wait a moment before you read the hints.
18. **Statements inside functions need `track = all`.** With the default `top`, statements run inside PL/pgSQL functions, procedures, DO blocks and triggers aren't recorded, so an index used only from there shows "no recorded use". Foreign-key checks are covered by the `drop_blocker` above; anything else isn't. If application logic lives in the database, set `pg_stat_index_queries.track = all` for the whole tracking window before you decide to drop anything.
19. **Failed and cancelled queries aren't recorded.** The slowest queries are the likeliest to be missed because they're most likely to hit a statement timeout or be cancelled. When PostgreSQL's own statistics show a scan that the tracker missed, `pg_index_usage` reports `unknown`.

## Overhead

The cost is per statement, so it shows most on tiny read-only statements. Measured on AWS `c7gd.xlarge`, PG 17.11, pgbench scale 100:

- **TPS (0.9, 10 × 120 s per mode, one instance):** `select_only` **−3.3%** (95% interval −4.4% to −2.2%) and `wide` **−2.9%** (−4.1% to −1.7%); `on` was slower in all 10 runs of both. Read/write `tpcb`: no measurable difference. Budget about 3% on a server doing mostly tiny primary-key lookups.
- **Earlier 3-run results** (0.6: −1.8% / −0.9%) were within noise and too optimistic.
- **CPU profile:** the extension's own functions are about 0.7% of all CPU samples, less than the TPS cost; where the rest goes is not yet known.
- **0.8:** recording index columns adds no measurable cost over 0.7 on the same instance.

Details and raw results: [BENCHMARK.md](BENCHMARK.md).

## What has been verified

| Where | Result |
|---|---|
| Native extension, PG 15–19 (Docker, CI; 19 since 27 Nov 2026) | Regression and TAP tests pass, including persistence after a real crash, eviction, flush across sessions and column sets across restarts |
| SQL edition, PG 16–19 | Regression tests pass (parsing, live pg_stat_plans, drop impact, statistics, upgrades) |
| Index lab, Docker PG 16–19 | 194 PASS, 0 FAIL, 5 KNOWN (27 Nov 2026, SQL edition 0.10; documented limits above: same name in two schemas, renamed index, recreated index) |
| Aurora PostgreSQL 17.11 writer (29 Oct 2026, SQL edition 0.9) | Index lab 123 PASS, 0 FAIL, 4 KNOWN; plan source `aurora_stat_plans` |
| Aurora PostgreSQL 17.9 (24 Oct 2026, SQL edition 0.4) | Index lab 115 PASS, 0 FAIL; reader instance tested |
| RDS for PostgreSQL 17.11 (29 Oct 2026, SQL edition 0.9) | Index lab 41 PASS, 0 FAIL, 2 KNOWN |
| pg_tle upgrade path (30 Oct 2026, pg_tle 1.5.2, PG 17 Docker) | 0.7 and 0.8 pg_tle installs update to 0.9; schema matches a fresh install |
| Upgrades to 0.11 (26 Dec 2026, Docker) | From v0.10.2 on PG 15–18 and from 0.10.3 on PG 15–19: native counters kept. SQL edition on PG 16 and later: packaged, pg_tle and plain installs |

Details: [TESTING.md](TESTING.md).

## Related work

- [Find unused indexes in PostgreSQL safely](https://walstack.io/insights/postgresql-find-unused-indexes): a guide by the maintainer that uses this idea.
- [pg_ash](https://github.com/NikolayS/pg_ash) and [pgsentinel](https://github.com/pgsentinel/pgsentinel): active session history (what sessions were waiting on). A different, complementary question.
- The README [compares this project](../README.md#how-it-compares) with `pg_stat_statements`, pg_qualstats, pg_stat_plans and HypoPG.
