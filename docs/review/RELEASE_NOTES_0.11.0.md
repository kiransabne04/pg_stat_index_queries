> [!WARNING]
> **Experimental: not yet run in production.** Try it on a test system first, and don't drop an index on its word alone.

Native library and SQL objects **0.11**, SQL edition `pg_index_deps` **0.11**. These notes cover everything since v0.10.2, the last tagged release. Version 0.10.3 was only available from `main` and was never tagged, so its changes are included here.

This release fixes two bugs that could make a used index look safe to drop.

## What was wrong in 0.10.3 and earlier

- **Rolling back an `ALTER TABLE` could lose an index's history (native).** The history moved to the rebuilt index before the transaction committed. After a rollback, or a rollback to a savepoint, the original index had none.
- **A verdict could say "drop candidate" for an index PostgreSQL had counted scans on (both editions).** Verdicts now use `idx_scan` too. If PostgreSQL counted scans but no query was recorded, the verdict is "unknown".

## Other changes since v0.10.2

Native edition:

- PostgreSQL 19 is supported.
- Column history marked incomplete no longer turns "complete" after a restart.
- A crash no longer loses the flag that says some statements weren't recorded.
- If memory runs out while the extension builds a statement's index list, that statement is skipped instead of failing the user's query.
- Two sessions that record the same new entry no longer cause an unnecessary eviction.

SQL edition, `index_drop_impact()`:

- Queries it can't compare now each get a "not compared" row. These are statements that contain a query, such as `COPY (query) TO` and `CREATE TABLE AS`, and queries whose text is missing.
- Other utility statements are counted in one summary row and no longer use up the query limit.
- An index you had already hidden with HypoPG stays hidden and isn't compared.

## Who should upgrade

Everyone on v0.10.2 or earlier, and anyone who built 0.10.3 from `main`. If you marked an index as unused with an earlier version, check it again after upgrading. History that was already lost doesn't come back.

## Upgrade steps

**Native edition.** Rebuild, restart, then update:

1. Run `make` and `sudo make install` with the `PG_CONFIG` of your server.
2. Restart PostgreSQL.
3. In each database that has the extension: `ALTER EXTENSION pg_stat_index_queries UPDATE TO '0.11';`

Saved counters are kept. If you come from v0.10.2, column history saved before the upgrade is marked incomplete, so `pg_index_column_usage` says "unknown" for it until you run `pg_stat_index_queries_reset()`, which also clears the counters. If you go back to v0.10.2 later, it ignores the new stats file and starts from zero.

**SQL edition.** No restart. Use the line that matches your install:

- **Packaged:** run `make -C sql_edition install`, then `ALTER EXTENSION pg_index_deps UPDATE TO '0.11';`
- **pg_tle:** run the new `sql_edition/install_pg_tle.sql`, then `ALTER EXTENSION pg_index_deps UPDATE;`
- **Plain `install.sql`:** there is no upgrade path. Run `DROP SCHEMA index_deps CASCADE;`, then the new `install.sql`. `CASCADE` also drops your own views that use this schema. Set `plan_source` again if you had changed it.

## What was tested

- **Upgrades to 0.11,** in Docker. Native counters were kept in every run, and upgraded objects matched a fresh install.
  - From the v0.10.2 tag: PostgreSQL 15.19, 16.15, 17.11 and 18.6. v0.10.2 doesn't support 19.
  - From 0.10.3: the same versions and 19.0.
  - The SQL edition was tested on 16 and later, for the packaged, pg_tle and plain installs.
- **Regression and TAP tests:** native on PostgreSQL 15 to 19, SQL edition on 16 to 19.
- **Assertion, ASan and UBSan builds:** the native tests and a stress run on PostgreSQL 17.12 and 19.0, with concurrent `ALTER TABLE` rebuilds that commit, roll back and roll back to a savepoint. No sanitizer report, assertion failure or PANIC.
- **pgbench select-only, local result from a laptop:** no measurable difference between 0.10.3 and 0.11 (spread in 11 undisturbed rounds: 0.10.3 4.9%, 0.11 3.4%; with the disturbed round 12: 51.5% and 13.7%).

## What wasn't tested

- **Aurora and RDS.** SQL edition 0.10 and 0.11 have not run on either. The last run there was 0.9, on 29 October 2026.
- **pg_tle on Aurora or RDS.** The updates from 0.9 and 0.10 were checked on community PostgreSQL only.
- **Overhead on dedicated hardware.** The last such measurement is native 0.9: −3.3% on `select_only` and −2.9% on `wide`.
- **Two-phase commit still loses history.** `COMMIT PREPARED` doesn't move an index's history after a rebuild. `PREPARE TRANSACTION` marks tracking as incomplete, so the verdict is "unknown".

Full list of changes: [CHANGELOG](https://github.com/kiransabne04/pg_stat_index_queries/blob/v0.11.0/CHANGELOG.md). Evidence: [release checklist](https://github.com/kiransabne04/pg_stat_index_queries/blob/v0.11.0/docs/review/RELEASE_CHECKLIST.md).
