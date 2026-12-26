# pg_stat_index_queries

See which PostgreSQL queries use an index, how often they use it, and what could change if you drop it.

> [!WARNING]
> **Experimental.** Try it outside production and cover a full workload cycle before acting on a drop verdict.

```sql
SELECT indexname, queries, verdict
  FROM pg_index_usage
 WHERE indexname = 'orders_customer_id_idx';
```

| indexname | queries | verdict |
|---|---:|---|
| orders_customer_id_idx | 2 | used by 2 queries |

| Where PostgreSQL runs | Edition |
|---|---|
| Self-hosted PostgreSQL 15–19 | `pg_stat_index_queries` records executed index scans. On PG 16+, add `pg_index_deps` for drop-impact estimates. |
| Aurora PostgreSQL | `pg_index_deps` reads captured plans from `aurora_stat_plans` and estimates drop impact. |
| Amazon RDS for PostgreSQL | `pg_index_deps` estimates drop impact. Without a plan source it finds candidate queries in `pg_stat_statements`. |

## Install

**Self-hosted.** Run `make` and `sudo make install`. Add `pg_stat_index_queries` to `shared_preload_libraries`, set `compute_query_id = on`, and restart PostgreSQL. Run `CREATE EXTENSION pg_stat_index_queries;` in each database you want to track.

**RDS or Aurora.** Enable `pg_stat_statements` and install HypoPG for drop-impact checks. On Aurora, set `aurora_compute_plan_id = on` in the parameter group. Run `psql -f sql_edition/install.sql` in the target database. The full instructions cover prerequisites, upgrades, and pg_tle. [Installation guide](docs/INSTALL.md)

## Versions

| Distribution release | Native edition | SQL edition |
|---|---|---|
| 0.10.3 | Library 0.10.2, SQL objects 0.10 | 0.10 |
| 0.11.0 (unreleased) | Library and SQL objects 0.11 | 0.11 |

The distribution version identifies the release as a whole. `pg_extension.extversion` shows the installed SQL objects' version for either edition. [Changelog](CHANGELOG.md)

## Objects

**Native extension**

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

**SQL edition (`index_deps` schema)**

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

## Settings (native)

| Setting | Default | Notes |
|---|---|---|
| `pg_stat_index_queries.max` | 10000 | Tracked (index, query) pairs. Restart to change. Least recently seen evicted when full |
| `pg_stat_index_queries.track` | `top` | `top`, `all` (include statements inside functions), `none` |
| `pg_stat_index_queries.track_catalog` | off | Also track system catalog indexes |
| `pg_stat_index_queries.save` | on | Keep counters across restarts |
| `pg_stat_index_queries.save_interval` | 300s | Also save every this often (when they changed), so a crash loses at most this much. `0` = only at clean shutdown (a crash then loses everything) |
| `pg_stat_index_queries.flush_interval` | 1s | Each session counts in its own memory and moves the counts to shared memory this often (and when it disconnects). Other sessions see them up to this late; a session always sees its own. `0` = after every statement (0.5 behaviour, slower) |
| `pg_stat_index_queries.sample_rate` | 1.0 | Fraction of statements recorded; counts are scaled up. Below 1, counts are estimates and `pg_index_usage` reports unused indexes as "unknown" (a rarely used index can be missed) |

## Overhead

Benchmarks, raw results, and the run procedure are in [docs/BENCHMARK.md](docs/BENCHMARK.md).

## Tests

```bash
make installcheck                 # native regression and TAP
make -C sql_edition installcheck  # SQL edition regression and TAP (pg_stat_plans and HypoPG)
make test-all                     # both
```

Run as a non-root user. See [docs/TESTING.md](docs/TESTING.md).

## Docs

- [docs/GUIDE.md](docs/GUIDE.md): user guide: what it answers, use cases with queries, edge cases and limits
- [docs/INSTALL.md](docs/INSTALL.md): self-hosted, RDS, Aurora
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): how it works inside
- [docs/TESTING.md](docs/TESTING.md): test suites, what is and isn't verified
- [docs/PRD-and-Spec.md](docs/PRD-and-Spec.md): product requirements and full spec
- [docs/DECISIONS.md](docs/DECISIONS.md), [docs/ROADMAP.md](docs/ROADMAP.md)
- [AGENTS.md](AGENTS.md): instructions for coding agents (Codex, Claude Code)

## Limitations

- Native extension: self-hosted only (RDS/Aurora don't allow custom C extensions).
- On PG 15/16, Bitmap Index Scans always count as executed (Postgres builds their scan state at startup). On PG 17+ only a parallel-aware bitmap scan does.
- A crash loses the counts since the last periodic save (`save_interval`, default 5 minutes).
- SQL edition only sees queries whose plans were captured, and loses ones evicted from pg_stat_statements.
- `pg_index_query_stats` / `index_query_stats`: timing and buffers are per statement, not per index; a query using three indexes shows the same numbers on all three rows. `pct_calls_using_index` compares counters that are reset separately, so it can exceed 100 after a reset of one but not the other.
- Drop-impact uses generic-plan cost estimates, not measured latency. When the generic plan can't use the index although real plans did (typically a partial index whose predicate has a constant), the row says `unknown:` with `plan_changed` NULL: check that query with EXPLAIN and real values.

## Related work

- [pg_stat_statements](https://www.postgresql.org/docs/current/pgstatstatements.html): per-query stats, no index information
- [pg_qualstats](https://github.com/powa-team/pg_qualstats): predicates used, not the index the planner chose
- [pg_stat_plans](https://github.com/pganalyze/pg_stat_plans): plans per query; the SQL edition reads it
- [HypoPG](https://github.com/HypoPG/hypopg): hypothetical and hidden indexes; used by `index_drop_impact()`
- [Finding unused PostgreSQL indexes](https://walstack.io/insights/postgresql-find-unused-indexes) (walstack.io, by the maintainer): a guide that uses this idea
- [pg_ash](https://github.com/NikolayS/pg_ash), [pgsentinel](https://github.com/pgsentinel/pgsentinel): active session history (what sessions were waiting on); a different, complementary question

## Contributing, security, support

- Bugs and questions: [GitHub issues](https://github.com/kiransabne04/pg_stat_index_queries/issues). Pull requests: see [CONTRIBUTING.md](CONTRIBUTING.md).
- Vulnerabilities: report privately, see [SECURITY.md](SECURITY.md).
- Built and maintained by Kiran Sabne, an independent PostgreSQL performance consultant at [walstack.io](https://walstack.io). Need help with slow queries or index cleanup? See [PostgreSQL and AWS RDS/Aurora performance and index reviews](https://walstack.io/postgresql-performance-investigation), or start with the [free read-only PostgreSQL snapshot](https://walstack.io/snapshot).

## License

PostgreSQL License. See [LICENSE](LICENSE).
