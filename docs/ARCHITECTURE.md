# Architecture

## Native extension (`pg_stat_index_queries.c`)

The native module adapts `pg_stat_statements` patterns for the shared-memory hash and locks, hook registration and executor nesting, statistics persistence at startup and shutdown, and eviction by sorting shared entries under an exclusive lock. The project license includes the PostgreSQL Global Development Group notice for those portions. [Upstream source](https://github.com/postgres/postgres/blob/REL_17_STABLE/contrib/pg_stat_statements/pg_stat_statements.c)

```
ExecutorRun / ExecutorFinish / ProcessUtility   -> track nesting level; ProcessUtility also re-keys entries after REINDEX CONCURRENTLY (0.10)
ExecutorEnd                                     -> walk PlanState tree, add index OIDs to a backend-local pending table
before_shmem_exit (backend)                     -> flush pending counts when the session ends
shmem_request / shmem_startup                   -> shared hash + LWLock tranche; load saved file
on_shmem_exit (postmaster)                      -> save file at clean shutdown
background worker "saver" (0.10)               -> save file every save_interval when counters changed
```

### Capture (ExecutorEnd)
1. Skip when: not preloaded, parallel worker, `queryId = 0`, or nesting level excluded by `track`.
2. Walk the executed `PlanState` tree (`planstate_tree_walker`, root visited explicitly). Covers initPlans, subPlans, Append/MergeAppend children, BitmapAnd/Or.
3. For IndexScan / IndexOnlyScan / BitmapIndexScan nodes take `indexid` from the plan node.
4. **Executed vs planned:** IndexScan and IndexOnlyScan call `index_beginscan()` lazily on the first fetch (verified in PG 16 and 18 source), so a non-NULL `iss_ScanDesc` / `ioss_ScanDesc` means the scan ran. BitmapIndexScan builds its scan descriptor at init, so it can't tell by itself; its Bitmap Heap Scan decides (0.10.1). On PG 17+ the heap scan opens its table scan on the first fetch, so a non-NULL `ss_currentScanDesc` means the bitmap was built; a bitmap scan that never ran (e.g. one-time filter false) counts as planned, not executed. A parallel-aware bitmap heap scan may have run only in workers, so it counts as executed. On PG 15/16 the heap scan opens at init, so bitmap index scans always count as executed (approximation).
4a. **Columns (0.8):** for a scan that ran, the index columns in `indexqual` (and `indexorderby` for IndexScan / IndexOnlyScan) go into two `uint32` bitmasks, `cond_cols` and `order_cols`. Those expressions name index columns as `Var` with `varno = INDEX_VAR` and `varattno` = index column number (PG 15–18). Masks are OR'd per statement, into the pending entry and into the shared entry; columns above 32 (only with a larger `INDEX_MAX_KEYS`) are not recorded. A scan with no index condition (ordered scan, index-only count) records none. The 0.8 SQL function binds the C symbol `pg_stat_index_queries_0_8`; `pg_stat_index_queries` keeps the 8-column result, so a not-yet-updated extension works with the new library.
5. De-duplicate per statement: the first 64 distinct indexes are kept in an inline array and matched as they come; beyond that the array grows (palloc in executor memory) and is sorted and merged once at the end, so a statement over many partitions costs O(n log n). No cap since 0.10.1 (before, indexes past the 64th were not recorded).
6. Skip catalog indexes (`oid < FirstNormalObjectId`) unless `track_catalog`.
7. **Sampling (0.6):** with `sample_rate` < 1 a statement is recorded with that probability (`pg_prng_double`), and its counts are multiplied by `rint(1 / sample_rate)`. A skipped statement (or, from native 0.10.2, one not recorded for lack of memory) sets a shared `sampled` flag (written only when it was not already set; setting it marks the counters for the next periodic snapshot, so a crash keeps it even when only skipped statements ran), shown by `pg_stat_index_queries_sampled()` and used by `pg_index_usage` to report "unknown" instead of "no recorded use".

### REINDEX CONCURRENTLY (0.10)
REINDEX CONCURRENTLY swaps in a new index (new OID) under the old name and drops the old one. For every `ReindexStmt` the ProcessUtility hook flushes the session's counts and records name + schema of each index tracked in the current database (allocated in `PortalContext`, which survives the command's internal commits). After the command succeeds, an index whose old OID is gone and whose name resolves to another OID gets its entries moved under the exclusive lock, merged with entries the new index already has. Plain REINDEX keeps the OID, so nothing moves. Not moved: other sessions' unflushed counts, and tables finished by a SCHEMA/DATABASE run that later failed.

### ALTER TABLE rebuilding indexes (0.10.1)

`ALTER COLUMN TYPE` and, on PostgreSQL 17+, `SET EXPRESSION` can rebuild indexes under new OIDs by reusing their definitions. The utility hook captures definitions for tracked indexes on the table and its partitions. If the old OID disappears and its name resolves to an index on the same table with the same definition, the hook queues an OID mapping. At commit it moves the shared hash entries in command order. A rollback discards the mapping, and releasing a savepoint passes its mappings to the enclosing transaction.

Definitions are read with `indexdef_nowait()`: `pg_get_indexdef_string` locks the index's table, and the capture runs before ALTER TABLE takes its own locks, so waiting there while holding the index could deadlock with another session and fail the user's ALTER. It locks the table, then the index, without waiting, and skips the index when either is busy or gone.

History is left behind on purpose (missing a carry-over is better than giving an index another's history) when: another session holds a conflicting lock on the table or index at that moment; the rebuilt definition prints differently (an expression index on a column changed from `text` to `varchar` prints `lower((s)::text)` instead of `lower(s)`); or the statement also adds or drops an index or constraint. The rebuilt index then shows no recorded use: **that is not evidence that it was never used.** There is no counter for skipped transfers yet; `log_min_messages = debug1` shows each capture (`ALTER TABLE may rebuild N tracked indexes`).

### Cursors and EXPLAIN (0.10)
- The query inside `DECLARE CURSOR` gets no query ID from PostgreSQL (only the DECLARE statement is jumbled), so it was never recorded. ProcessUtility now jumbles that query (`JumbleQuery`, copying the tree first when it is read-only), giving it the ID the same query has on its own. The cursor's ExecutorEnd runs at CLOSE, COMMIT, or (WITH HOLD) at COMMIT when it is materialized.
- `CLOSE` and `DISCARD` don't count as nesting (like EXECUTE), so a cursor closed with CLOSE is recorded as top level.
- Plain EXPLAIN (no ANALYZE) runs ExecutorStart/End without executing; such executions (`EXEC_FLAG_EXPLAIN_ONLY`) are skipped. Before, with `track = all`, a bitmap index scan in a plain EXPLAIN counted as executed.

### Nesting
`EXECUTE` and `PREPARE` don't increase nesting (same as pg_stat_statements), so SQL-level prepared statements count as top level. Statements inside DO blocks, functions, CALL, EXPLAIN ANALYZE count as nested.

### Backend-local batching (0.6)
- Each backend adds its counts to a local hash (`TopMemoryContext`, same key) instead of the shared hash. Timestamps are the statement start (cached), so there is no clock call per statement.
- Flush to the shared hash: when `flush_interval` (default 1 s) has passed since the last flush, without waiting if the lock is busy (`LWLockConditionalAcquire`; the counts stay pending and are retried at the next statement); immediately when the pending table reaches 512 entries or `flush_interval = 0`; when the backend exits (`before_shmem_exit`); and before the backend reads the counters itself (`pg_stat_index_queries()`, `pg_stat_index_queries_info()`), so a session always sees its own counts.
- Flush updates existing entries under the shared LWLock with the per-entry spinlock, then inserts new entries under the exclusive LWLock.
- Why: in 0.5 every statement took the one shared LWLock and the entry spinlock, so on a busy server all cores kept writing the same cache lines (−3.4% on pgbench `-S`, 4 vCPU). Same model as PostgreSQL's own cumulative statistics (pending stats flushed about once a second).
- Cost: other sessions see a backend's counts up to `flush_interval` late; a backend crash loses its pending counts (a server crash also loses the counts since the last periodic save); `pg_stat_index_queries_reset()` drops the caller's pending counts, but other backends' pending counts arrive after the reset.

### Shared memory
- Key: `(dbid, indexrelid, queryid, toplevel)`, zero-padded with `memset` (HASH_BLOBS).
- Entry: `calls_executed`, `calls_planned`, `first_seen`, `last_seen`, spinlock.
- Locking: shared LWLock for lookup + spinlock for counters; exclusive LWLock only to insert or evict.
- Eviction: when full, sort by `last_seen`, remove the oldest 5% (at least 10); `dealloc` counts runs. A flush looks the key up again under the exclusive lock first, so a key another backend inserted in the meantime doesn't cause an eviction. If the sort array can't be allocated, nothing is evicted and the counts stay pending for the next flush.
- Out of memory while recording (native 0.10.2+): the statement's index list grows with `palloc_extended(MCXT_ALLOC_NO_OOM)`; if that fails, the statement is not recorded and the `sampled` flag is set, so the user's query never fails. Not covered: small fixed-size allocations in the backend-local hash tables (pending counts, known keys). dynahash can't return NULL there on PG 15 (`HASH_ENTER_NULL` asserts against its palloc allocator), and catching the error with `PG_TRY` isn't safe while a flush holds the LWLock; pg_stat_statements has the same exposure.

### Persistence (0.2)
- File `pg_stat/pg_stat_index_queries.stat`: header (magic + format version), PG major, count, dealloc, stats_reset, `sampled` (format 2, 0.6+), then fixed-size records (format 3, 0.8+: with `cond_cols` and `order_cols`; format 4, native 0.10.2+: also a `cols_complete` byte). Format 1 (0.2–0.5), 2 (0.6–0.7) and 3 (0.8–0.10.1) files are still read, so upgrading doesn't lose the counters; their entries get `cols_complete = false`, and `pg_index_column_usage` then says "unknown" instead of reporting a column as unused. Format 3 is treated as incomplete too: it didn't store the flag, so an entry loaded from a format 1/2 file was written back looking complete, and those entries can't be told apart.
- Written by the postmaster at clean shutdown (`on_shmem_exit`, exit code 0 only) to `.tmp`, then `durable_rename`.
- The shutdown save writes straight from the hash (all other processes have exited): no memory allocation and no spinlocks in the postmaster.
- **Periodic saves (0.10):** a background worker (`pg_stat_index_queries saver`, shared memory only, no database connection, restarted 10 s after a crash; always registered, so it takes one `max_worker_processes` slot and `save_interval` can be raised by a reload) writes a snapshot with the same layout to **`pg_stat_tmp/pg_stat_index_queries.snap`** every `save_interval` (default 300 s), when a flush or reset changed the counters since its last save (`dirty` flag, set at most once per save by flushes).
  - It copies the entries under the shared LWLock (per-entry spinlock), writes and fsyncs `.tmp` without the lock, renames under the shared lock only if no reset ran meanwhile (`reset_count`, bumped under the exclusive lock; the reset also removes both files), and fsyncs the directory after releasing the lock. Backends never wait for the disk.
  - `pg_stat_tmp` is left out of base backups, so a replica made with `pg_basebackup` doesn't start with its primary's counters (a file in `pg_stat/` would be copied).
- Loading, when shared memory is created (also after a crash): the shutdown file, if there is one, wins and both files are removed. Otherwise, with periodic saves on, the snapshot is loaded and kept. After a load the state is marked dirty, so a fresh snapshot follows within `save_interval` (a crash soon after a clean restart keeps the counters). With `save_interval = 0` or `save = off` no snapshot is used, as in 0.2–0.9. A crash loses at most `save_interval` + `flush_interval` of counts; `stats_reset` is unchanged.
- The worker removes the snapshot when a reload sets `save = off` or `save_interval = 0`.
- Any mismatch or short read: LOG "ignoring invalid … file", discard everything, delete the file.

### SQL objects
- `pg_stat_index_queries()` set-returning function (materialized SRF) and view.
- Helper views join `pg_class` / `pg_index` for names; `pg_index_dependents_rollup` maps child indexes to their partitioned parent with `pg_partition_root()` and reports `calls_executed` as the max per partition (lower bound on statements) and `partition_scans_executed` as the sum. `pg_index_no_dependents` (0.3) uses the same mapping: a partitioned index is used if any index in its tree is, and attached partition indexes aren't listed on their own.
- `pg_index_sole_path` (0.9) uses the same mapping (max per partition index, then summed over top-level and nested), groups by (index, table, queryid) and compares the indexes one query executed with on one table: one = `high`, several = `medium` (listed in `other_indexes`), `calls_executed = 0` = `low`. It is SQL only; the counters already hold everything it needs.
- `pg_index_query_stats` (0.4) is a view over a PL/pgSQL function that joins `pg_index_dependents` to pg_stat_statements on (queryid, toplevel), summing over roles. It finds pg_stat_statements through `pg_extension` when called, so there is no install-time dependency and dropping pg_stat_statements isn't blocked; without it the view raises an error with a hint. `blk_read_time`/`blk_write_time` were renamed `shared_blk_*_time` in PG 17, so those two are read through `to_jsonb(row)` and one query text works on 15–18. The SQL edition's `index_deps.index_query_stats` (0.3) does the same over `index_deps.index_dependents`, joined on queryid only.

### Table and column statistics (0.7; SQL edition 0.6)
- `pg_index_table_stats`, `pg_index_column_stats` and `pg_index_hints()` (in the SQL edition: `index_deps.index_table_stats`, `index_column_stats`, `index_hints()`) put the planner's own statistics next to each index: `pg_class`, `pg_stat_user_tables` / `_indexes`, `pg_stats` and `pg_statistic_ext`. They never run ANALYZE and never read table data.
- Both editions are generated from one source, `scripts/stats_objects.sql.in`: `scripts/gen_stats_objects.py native|sql` fills in the name prefix and prints the objects, which are pasted into each version script (version scripts must be self-contained). The regression test is shared the same way (`scripts/stats_test.sql.in`).
- Partitioned tables are summed over their leaf partitions (`pg_partition_tree`). Expression key columns take the statistics ANALYZE stores under the index's name. `last_idx_scan` (PG 16+) is read through `to_jsonb(row)` so one definition works on 15–18.
- `stats_stale` uses autovacuum's analyze rule (more than 50 rows + 10% changed since the last analyze, per partition), or never analyzed.
- `skewed`: the top value covers at least 10% of rows and either 5× the average share of a value or 10× the share of the rarest common value. The second clause catches few-valued columns (e.g. 95 / 4.5 / 0.5% over 3 values), where 5× the average share is above 100%.
- Hints feed `pg_index_usage.hints` / `index_usage.hints`, and `index_drop_impact`'s `note` mentions stale or missing statistics.

## SQL edition (`sql_edition/pg_index_deps--0.1.sql`)

```
plan_source()        adapter: aurora_stat_plans | pg_stat_plans | none | test table
plan_index_usage     regex over text plans: Index [Only] Scan [Backward] using IDX on TBL, Bitmap Index Scan on IDX
index_dependents     resolve names -> OIDs (table name from the same line or the Bitmap Heap Scan line);
                     same name in two schemas -> ambiguous = true
index_no_dependents  indexes not referenced by any captured plan (partition-aware; empty when plan_source = none)
index_drop_impact()  candidates: native extension > captured plans > statements mentioning the table
                     for each: EXPLAIN (GENERIC_PLAN, FORMAT JSON) -> hypopg_hide_index -> EXPLAIN -> unhide
```

Query text comes from pg_stat_statements, which isn't always valid SQL: typed literals are normalized to `interval $4` and prepared statements are stored as `PREPARE name(types) AS …`. `index_deps.explainable_query()` rewrites both (`$4::interval`; inner query with `$n::declared_type`) before EXPLAIN; the `query` column still shows the original text.

Safety of `index_drop_impact`:
- HypoPG's hidden-index list lives in backend memory, not in the transaction, so every error path calls `hypopg_unhide_index` explicitly; tests check `hypopg_hidden_indexes()` is empty afterwards.
- `p_timeout_ms` is a time budget for the whole call (default 30 s); non-read statements skipped unless `p_include_dml`.
- Planning evaluates IMMUTABLE functions with constant arguments as the caller, so a query is planned only when a role with the caller's privileges recorded it (`pg_has_role(userid, current_user, 'USAGE')` on a pg_stat_statements row of that query ID), unless `p_trust_other_roles`. SET ROLE to the recording role is no barrier: code in the query can switch back.
- Other extensions' objects (HypoPG, pg_stat_statements, pg_stat_index_queries, the plan sources) are called by their extension's schema (`index_deps.ext_function` / `ext_relation`); `index_drop_impact` runs with `search_path = pg_catalog, pg_temp` and switches to the caller's only to rewrite and EXPLAIN the query text. Query text containing `;` is skipped.
- Only EXPLAIN is run; queries are never executed.
- A generic plan can differ from the plans that actually ran. When it doesn't use the index but recorded plans of that query did, or the index is partial with a constant in its predicate (`WHERE status = 'open'` can't be proven from `status = $1`, since pg_stat_statements replaced the constant), `plan_changed` is NULL and `note` starts with `unknown:`. Reporting "unchanged" there would make the index look safe to drop. Predicates without constants (`WHERE deleted_at IS NULL`) still plan normally. With no plan source, a constant-predicate partial index is reported unknown for every candidate the generic plan doesn't use it for, including ones that never needed it: noisy but never falsely "unchanged".
