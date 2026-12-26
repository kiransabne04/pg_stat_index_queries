# Release checklist: v0.11.0 (native 0.11, SQL edition 0.11)

Tick every line before tagging. Record the evidence (command, result, date) next to it. The last tag is v0.10.2. Version 0.10.3 was only available from `main` and is not to be tagged.

## Code and tests

- [x] PRs #15 to #21 merged to main in order (26 Dec 2026, `b8bc1e8`, same content as `a2b0bf6`); CI green on main (run 51950320702, 9 of 9 jobs).
- [x] `make COPT=-Werror` warning-free on PG 15–19 (Docker, `a2b0bf6`).
- [x] Native: 13 regression suites and 134 TAP checks pass on PG 15–19 (Docker, `a2b0bf6`).
- [x] SQL edition: 9 suites and 85 TAP checks pass on PG 16–19 (Docker, `a2b0bf6`).
- [x] Upgrades from the v0.10.2 tag (PG 15–18) and from 0.10.3 (PG 15–19): native counters kept, upgraded objects equal a fresh install (26 Dec 2026, [TESTING.md](../TESTING.md#upgrades-to-011-26-dec-2026)).
- [x] Assertion + ASan/UBSan build, `make installcheck`, PG 17.12 and 19.0: pass, no sanitizer reports (26 Dec 2026).
- [x] `test/stress/stress.sh`, `DUR=120`, PG 17.12 and 19.0, with rebuilds that commit, roll back and roll back to a savepoint: NO FINDINGS (26 Dec 2026, [TESTING.md](../TESTING.md#rerun-for-0110-26-dec-2026)).
- [x] Index lab in Docker, PG 17: 194 PASS, 0 FAIL, 5 KNOWN; simulated RDS: 112 PASS, 0 FAIL, 2 KNOWN (`a2b0bf6`).

## Managed Postgres

- [ ] Aurora PostgreSQL 17, SQL edition 0.11: lab run with 0 FAIL, plan source `aurora_stat_plans`. Commands: [AURORA-VALIDATION.md](../AURORA-VALIDATION.md).
- [ ] RDS for PostgreSQL 17, SQL edition 0.11: lab run with 0 FAIL.
- [ ] `lab-aws.sh status` prints nothing after `down`.

If you release without these runs, leave "What wasn't tested" in the release notes as it is. If they pass, update that section, TESTING.md and GUIDE.md.

## Performance

- [x] 0.10.3 vs 0.11, pgbench select-only, local laptop run, not publishable: no measurable difference ([results](../../bench/results/2026-12-26-docker-m5-0.10.3-vs-0.11-notpublishable.md)).
- [ ] 0.10.2 or 0.10.3 vs 0.11 on a dedicated instance. Not done; stated in the release notes.

## Versions and docs

- [x] `default_version` is 0.11 in both control files; `META.json` and `CITATION.cff` say 0.11.0.
- [x] README version table, SECURITY.md, INSTALL, GUIDE, ROADMAP and TESTING updated. CHANGELOG and ROADMAP say that 0.10.3 was never tagged.
- [x] Release notes: [RELEASE_NOTES_0.11.0.md](RELEASE_NOTES_0.11.0.md), covering everything since v0.10.2.
- [x] Working tree and git history searched for cloud hostnames, IP addresses, account IDs, keys, passwords and email addresses (26 Dec 2026). Only the local playground password, `example.com` addresses and public contact addresses were found.
- [ ] The owner has checked for customer and employer names. A pattern search can't recognise them.

## Tag and publish

- [ ] Final commit, on the day of the tag: replace "unreleased" in the CHANGELOG heading with the date, and add `date-released` to CITATION.cff.
- [ ] CI green on that commit.
- [ ] Annotated tag `v0.11.0` pushed; CI green on the tag.
- [ ] GitHub pre-release created from the release notes.
