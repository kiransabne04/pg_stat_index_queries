\echo Use "ALTER EXTENSION pg_index_deps UPDATE TO '0.11'" to load this file. \quit

CREATE OR REPLACE VIEW index_deps.index_no_dependents AS
SELECT n.nspname AS schemaname,
       t.relname AS tablename,
       i.relname AS indexname,
       x.indexrelid,
       coalesce((SELECT sum(pg_relation_size(p.relid))
                   FROM pg_partition_tree(x.indexrelid) p),
                pg_relation_size(x.indexrelid))::bigint AS index_bytes,
       index_deps.resolved_plan_source() AS source
  FROM pg_index x
  JOIN pg_class i ON i.oid = x.indexrelid
  JOIN pg_class t ON t.oid = x.indrelid
  JOIN pg_namespace n ON n.oid = i.relnamespace
  LEFT JOIN index_deps.index_table_stats ts ON ts.indexrelid = x.indexrelid
 WHERE index_deps.resolved_plan_source() <> 'none'
   AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'index_deps')
   AND n.nspname NOT LIKE 'pg_toast%'
   AND NOT x.indisprimary
   AND NOT x.indisunique
   AND NOT i.relispartition
   AND coalesce(ts.idx_scan, 0) = 0
   AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = x.indexrelid)
   AND NOT EXISTS (SELECT 1 FROM index_deps.index_dependents d
                    WHERE coalesce(pg_partition_root(d.indexrelid), d.indexrelid) = x.indexrelid)
   AND NOT EXISTS (SELECT 1 FROM index_deps.unresolved_plan_indexes u
                    WHERE u.table_hint IS NULL OR u.table_hint = t.relname
                       OR u.table_hint IN (SELECT pt.relname FROM pg_partition_tree(t.oid) a
                                             JOIN pg_class pt ON pt.oid = a.relid));

CREATE OR REPLACE VIEW index_deps.index_usage AS
WITH idx AS (
    SELECT n.nspname AS schemaname, t.relname AS tablename, i.relname AS indexname,
           x.indexrelid, x.indisvalid, t.oid AS tableoid,
           coalesce((SELECT sum(pg_relation_size(p.relid))
                       FROM pg_partition_tree(x.indexrelid) p),
                    pg_relation_size(x.indexrelid))::bigint AS index_bytes
      FROM pg_index x
      JOIN pg_class i ON i.oid = x.indexrelid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'index_deps')
       AND n.nspname NOT LIKE 'pg_toast%'
       AND NOT i.relispartition
),
dep AS (
    SELECT coalesce(pg_partition_root(d.indexrelid), d.indexrelid) AS indexrelid,
           count(DISTINCT d.queryid) AS queries, sum(d.calls)::bigint AS calls,
           bool_or(d.ambiguous) AS ambiguous
      FROM index_deps.index_dependents d
     GROUP BY 1
),
unres AS (
    SELECT u.table_hint, string_agg(DISTINCT u.index_name, ', ') AS names
      FROM index_deps.unresolved_plan_indexes u
     GROUP BY 1
)
SELECT idx.schemaname, idx.tablename, idx.indexname, idx.indexrelid,
       r.index_role, r.index_notes, r.drop_blocker, idx.index_bytes,
       coalesce(dep.queries, 0) AS queries,
       coalesce(dep.calls, 0) AS calls,
       CASE
         WHEN index_deps.resolved_plan_source() = 'none'
           THEN 'unknown: no plan source (use index_drop_impact to test queries)'
         WHEN dep.queries > 0
           THEN format('used by %s %s', dep.queries, CASE WHEN dep.queries = 1 THEN 'query' ELSE 'queries' END)
                || CASE WHEN dep.ambiguous THEN ' (ambiguous name: may be another schema''s index)' ELSE '' END
         WHEN un.names IS NOT NULL
           THEN 'unknown: plans on this table name ' || un.names || ', which no longer exists (renamed or dropped?)'
         WHEN NOT idx.indisvalid
           THEN 'invalid: never used by the planner; drop it or REINDEX'
         WHEN ts.idx_scan > 0
           THEN 'unknown: PostgreSQL counted scans, but no captured query uses this index'
                || coalesce('; ' || r.drop_blocker, '')
         WHEN r.drop_blocker IS NOT NULL
           THEN 'no captured query uses it, but ' || r.drop_blocker
         ELSE 'no captured query uses it: drop candidate (check on replicas and over a full business cycle)'
       END AS verdict,
       index_deps.resolved_plan_source() AS source,
       index_deps.index_hints(idx.indexrelid) AS hints,
       coalesce(ts.idx_scan, 0) AS idx_scan,
       ts.last_idx_scan
  FROM idx
  CROSS JOIN LATERAL index_deps.index_role(idx.indexrelid) r
  LEFT JOIN index_deps.index_table_stats ts ON ts.indexrelid = idx.indexrelid
  LEFT JOIN dep ON dep.indexrelid = idx.indexrelid
  LEFT JOIN LATERAL (
       SELECT string_agg(DISTINCT u.names, ', ') AS names
         FROM unres u
        WHERE u.table_hint IS NULL OR u.table_hint = idx.tablename
           OR u.table_hint IN (SELECT pt.relname FROM pg_partition_tree(idx.tableoid) a
                                 JOIN pg_class pt ON pt.oid = a.relid)) un ON true;
