# pg_stat_index_queries: which queries use a PostgreSQL index?

PostgreSQL tells you how often an index was scanned. It doesn't tell you which queries used it. This project does: give it an index and it lists the queries that depend on it, how often they ran and when they last ran. Use it to check what could break before you drop an index.

Works on self-hosted PostgreSQL 15–19 (C extension), and on Amazon RDS and Aurora PostgreSQL 16+ (SQL edition, with less information on plain RDS).

Built by [Kiran Sabne](https://walstack.io/about), who runs [WalStack](https://walstack.io), an independent PostgreSQL performance consulting practice.

> [!WARNING]
> **Experimental: not yet run in production.** Try it on a test system first, and don't drop an index on its word alone.

```sql
SELECT indexname, calls, query
  FROM pg_index_query_stats
 WHERE indexname = 'orders_customer_id_idx'
 ORDER BY calls DESC;
```

```
       indexname        | calls |                      query
------------------------+-------+--------------------------------------------------
 orders_customer_id_idx |     3 | select * from orders where customer_id=$1
 orders_customer_id_idx |     1 | select count(*) from orders where customer_id=$1
```

## Which edition should I use?

Use the C extension if you run your own server, and the SQL edition on RDS or Aurora. You can install both on a self-hosted server.

| | Self-hosted | Aurora PostgreSQL | Plain RDS for PostgreSQL |
|---|---|---|---|
| Edition | `pg_stat_index_queries` (C) | `pg_index_deps` (SQL) | `pg_index_deps` (SQL) |
| Which queries use this index? | Yes, from executed plans | Yes, for queries whose plans Aurora captured | No: RDS has no captured plans |
| How often did they run? | Yes | Approximate | No |
| When did they last use it? | Yes | No | No |
| What if I drop it? | PG 16+, with the SQL edition and HypoPG | PG 16+, with HypoPG | PG 16+, with HypoPG. It checks statements that mention the table |

## Install on self-hosted PostgreSQL

Build the extension, preload it and restart. On Debian or Ubuntu with the [PGDG packages](https://wiki.postgresql.org/wiki/Apt), for PostgreSQL 17:

```bash
sudo apt-get install -y build-essential git postgresql-server-dev-17
git clone https://github.com/kiransabne04/pg_stat_index_queries.git
cd pg_stat_index_queries
make PG_CONFIG=/usr/lib/postgresql/17/bin/pg_config
sudo make install PG_CONFIG=/usr/lib/postgresql/17/bin/pg_config
```

Add this to `postgresql.conf`, keeping any libraries already listed, then restart PostgreSQL:

```
shared_preload_libraries = 'pg_stat_statements,pg_stat_index_queries'
compute_query_id = on
```

Then, in each database you want to look at:

```sql
CREATE EXTENSION pg_stat_statements;   -- query text and timing
CREATE EXTENSION pg_stat_index_queries;
```

Do the same on every replica. Upgrades and the optional SQL edition are in the [installation guide](docs/INSTALL.md).

## Install on Amazon RDS or Aurora

The SQL edition is one script and needs no custom C extension. First check the parameter group: `shared_preload_libraries` must include `pg_stat_statements`. On Aurora, also set `aurora_compute_plan_id = on`.

```sql
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS hypopg;
```

From a clone of this repository, with `DATABASE_URL` set to your connection string:

```bash
psql "$DATABASE_URL" -f sql_edition/install.sql
```

The [installation guide](docs/INSTALL.md#3-amazon-aurora-postgresql-sql-edition) covers privileges, pg_tle and upgrades.

## Common questions

### Which queries use this index?

On a self-hosted server, run the query at the top of this page. `calls` is how often the query ran in total; `index_calls_executed` in the same view counts the runs that used the index. On Aurora:

```sql
SELECT indexname, queryid, calls, scan_types
  FROM index_deps.index_dependents
 WHERE indexname = 'orders_customer_id_idx';
```

### Is it safe to drop an unused index in PostgreSQL?

Only after you check that it enforces no constraint, that no replica uses it, and that you've watched a full business cycle, including month-end jobs. `pg_index_usage` gives one verdict per index and names anything that blocks the drop. The guide [Find unused indexes in PostgreSQL safely](https://walstack.io/insights/postgresql-find-unused-indexes) goes through the steps.

```sql
SELECT indexname, verdict, drop_blocker, tracked_since
  FROM pg_index_usage
 WHERE tablename = 'orders';
```

### Why isn't `idx_scan = 0` enough to drop an index?

`idx_scan` counts scans on one server since its statistics were last reset. It misses scans on replicas and jobs that haven't run since the reset, and an index with no scans can still enforce a primary key or unique constraint.

### What happens to my queries if I drop this index?

`index_drop_impact()` in the SQL edition estimates it on PG 16+. It hides the index from your session with HypoPG, plans each query again and compares the costs. It runs `EXPLAIN` only: it never executes your queries or drops anything.

```sql
SELECT queryid, cost_ratio, plan_changed, note
  FROM index_deps.index_drop_impact('public.orders_customer_id_idx');
```

### Does it work on Amazon RDS, Aurora or Supabase?

RDS and Aurora: yes, with the SQL edition, tested on RDS for PostgreSQL 17.11 and on Aurora PostgreSQL 17.9 and 17.11. Supabase: not tested.

### Is it safe to run in production?

That isn't proven yet: it has not been run in production. The C extension loads into every PostgreSQL backend, so a bug there could affect the whole server. It writes only its own counters and never touches your tables. Its [tests](docs/TESTING.md) cover PostgreSQL 15–19, including crash recovery and sanitizer builds.

### How much overhead does it add?

About 3% lower throughput on tiny read-only queries, and no measurable difference on a mixed read/write workload. That was native version 0.9 on PostgreSQL 17.11, one 4-vCPU AWS server and ten runs per mode. See the [benchmark](docs/BENCHMARK.md). The SQL edition adds no executor hooks; it reads statistics when you query it.

## How it compares

These tools answer nearby questions, and this project builds on three of them: `pg_stat_statements`, `pg_stat_plans` and HypoPG.

| Tool | What it tells you | Queries per index? |
|---|---|---|
| [`pg_stat_user_indexes`](https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ALL-INDEXES-VIEW) | Scans and tuples read per index | No |
| [`pg_stat_statements`](https://www.postgresql.org/docs/current/pgstatstatements.html) | Planning and execution statistics per query | No |
| [`pg_qualstats`](https://github.com/powa-team/pg_qualstats) | Predicates used in `WHERE` and `JOIN` clauses | No, it records columns and operators |
| [`pg_stat_plans`](https://github.com/pganalyze/pg_stat_plans) | Call counts, times and `EXPLAIN` text per plan (PG 16+) | Only by searching the plan text |
| [HypoPG](https://github.com/HypoPG/hypopg) | Whether a plan would use a hypothetical index, or change without an existing one | No, you supply the query |
| This project | The queries that use each index, and the estimated effect of dropping it | Yes |

## Limits

These five can lead you to drop an index you need:

1. **The tracking window is too short.** A monthly report's index looks unused until the report runs. Check `tracked_since`.
2. **Replicas weren't checked.** Each server records only its own queries.
3. **Statements inside functions are skipped by default.** Set `pg_stat_index_queries.track = all` if your application logic lives in functions, procedures or triggers.
4. **Failed and cancelled queries aren't recorded.** The slowest queries are the most likely to time out, so they are the most likely to be missing.
5. **Drop impact is a planner cost estimate, not a latency.** Test important queries with real values before you drop anything.

Two fixes are not merged into `main` or released yet. Without them, rolling back an `ALTER TABLE` can lose an index's recorded history, and a verdict can say "drop candidate" even though PostgreSQL's own `idx_scan` counted scans. Until you have 0.11, check `idx_scan` yourself.

The [full list of limits](docs/GUIDE.md#where-the-answers-stop-being-reliable) is in the user guide.

## Versions

One distribution version covers both editions. `pg_extension.extversion` shows the version of the installed SQL objects.

| Distribution release | Native edition | SQL edition |
|---|---|---|
| 0.10.3 | Library 0.10.2, SQL objects 0.10 | 0.10 |
| 0.11.0 (unreleased) | Library and SQL objects 0.11 | 0.11 |

Changes are in the [changelog](CHANGELOG.md).

## Documentation

- [User guide](docs/GUIDE.md): use cases with queries, every view and setting, edge cases
- [Installation](docs/INSTALL.md): self-hosted, RDS, Aurora, upgrades
- [Benchmark](docs/BENCHMARK.md) and [testing](docs/TESTING.md): what was measured and verified
- [Architecture](docs/ARCHITECTURE.md), [decisions](docs/DECISIONS.md), [requirements](docs/PRD-and-Spec.md) and [roadmap](docs/ROADMAP.md)

## Contributing and security

Bug reports and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). Coding agents should read [AGENTS.md](AGENTS.md). Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## Professional support

This project is free, and questions about it are welcome in [GitHub issues](https://github.com/kiransabne04/pg_stat_index_queries/issues).

For help with slow queries or index cleanup on your own database, see WalStack's [PostgreSQL performance investigation](https://walstack.io/postgresql-performance-investigation) or start with the [free read-only snapshot](https://walstack.io/snapshot).

## Licence

PostgreSQL License. See [LICENSE](LICENSE).
