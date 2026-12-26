\echo Use "ALTER EXTENSION pg_stat_index_queries UPDATE TO '0.11'" to load this file. \quit

CREATE OR REPLACE VIEW pg_index_no_dependents AS
    SELECT n.nspname AS schemaname,
           t.relname AS tablename,
           i.relname AS indexname,
           x.indexrelid,
           coalesce((SELECT sum(pg_relation_size(p.relid))
                       FROM pg_partition_tree(x.indexrelid) p),
                    pg_relation_size(x.indexrelid))::bigint AS index_bytes,
           info.stats_reset AS tracked_since
      FROM pg_index x
      JOIN pg_class i ON i.oid = x.indexrelid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
      CROSS JOIN pg_stat_index_queries_info() info
      LEFT JOIN pg_index_table_stats ts ON ts.indexrelid = x.indexrelid
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
       AND n.nspname NOT LIKE 'pg_toast%'
       AND NOT x.indisprimary
       AND NOT x.indisunique
       AND NOT i.relispartition
       AND NOT coalesce(CASE WHEN current_setting('server_version_num')::int >= 160000
                             THEN ts.last_idx_scan >= info.stats_reset
                             ELSE ts.idx_scan > 0 END, false)
       AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = x.indexrelid)
       AND NOT EXISTS (
            SELECT 1 FROM pg_stat_index_queries() s
             WHERE coalesce(pg_partition_root(s.indexrelid), s.indexrelid) = x.indexrelid
               AND s.calls_executed > 0
               AND s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database()));

CREATE OR REPLACE VIEW pg_index_usage AS
WITH info AS (
    SELECT stats_reset, dealloc, pg_stat_index_queries_sampled() AS sampled
      FROM pg_stat_index_queries_info()
),
idx AS (
    SELECT n.nspname AS schemaname, t.relname AS tablename, i.relname AS indexname,
           x.indexrelid, x.indisvalid,
           coalesce((SELECT sum(pg_relation_size(p.relid))
                       FROM pg_partition_tree(x.indexrelid) p),
                    pg_relation_size(x.indexrelid))::bigint AS index_bytes
      FROM pg_index x
      JOIN pg_class i ON i.oid = x.indexrelid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
       AND n.nspname NOT LIKE 'pg_toast%'
       AND NOT i.relispartition
),
used AS (
    SELECT coalesce(pg_partition_root(s.indexrelid), s.indexrelid) AS indexrelid,
           count(DISTINCT s.queryid) AS queries,
           sum(s.calls_executed)::bigint AS calls_executed,
           max(s.last_seen) AS last_seen
      FROM pg_stat_index_queries() s
     WHERE s.calls_executed > 0
       AND s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
       AND EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = s.indexrelid)
     GROUP BY 1
)
SELECT idx.schemaname, idx.tablename, idx.indexname, idx.indexrelid,
       r.index_role, r.index_notes, r.drop_blocker, idx.index_bytes,
       coalesce(used.queries, 0) AS queries,
       coalesce(used.calls_executed, 0) AS calls_executed,
       used.last_seen,
       info.stats_reset AS tracked_since,
       CASE
         WHEN used.queries > 0
           THEN format('used by %s %s', used.queries, CASE WHEN used.queries = 1 THEN 'query' ELSE 'queries' END)
                || CASE WHEN info.sampled THEN ' (counts may be incomplete or estimated)' ELSE '' END
         WHEN NOT idx.indisvalid
           THEN 'invalid: never used by the planner; drop it or REINDEX'
         WHEN info.dealloc > 0
           THEN format('unknown: %s entries were evicted since %s (raise pg_stat_index_queries.max)',
                       info.dealloc, info.stats_reset)
         WHEN info.sampled
           THEN format('unknown: some statements or index history were not recorded since %s; a rarely used index can be missed',
                       info.stats_reset)
         WHEN CASE WHEN current_setting('server_version_num')::int >= 160000
                   THEN ts.last_idx_scan >= info.stats_reset
                   ELSE ts.idx_scan > 0 END
           THEN CASE WHEN current_setting('server_version_num')::int >= 160000
                     THEN format('unknown: PostgreSQL counted scans since %s, but no query was recorded (nested statements, cancelled queries, or missing query IDs)', info.stats_reset)
                     ELSE 'unknown: PostgreSQL counted scans, but no query was recorded; scans may predate tracking on PostgreSQL 15'
                END || coalesce('; ' || r.drop_blocker, '')
         WHEN r.drop_blocker IS NOT NULL
           THEN format('no recorded use since %s, but %s', info.stats_reset, r.drop_blocker)
         ELSE format('no recorded use since %s: drop candidate (check replicas and a full business cycle)',
                     info.stats_reset)
       END AS verdict,
       pg_index_hints(idx.indexrelid) AS hints,
       coalesce(ts.idx_scan, 0) AS idx_scan,
       ts.last_idx_scan
  FROM idx
  CROSS JOIN info
  CROSS JOIN LATERAL pg_index_role(idx.indexrelid) r
  LEFT JOIN pg_index_table_stats ts ON ts.indexrelid = idx.indexrelid
  LEFT JOIN used ON used.indexrelid = idx.indexrelid;
