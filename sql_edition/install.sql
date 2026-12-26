-- pg_index_deps 0.11, plain install (generated, do not edit)
CREATE SCHEMA IF NOT EXISTS index_deps;
SET search_path = index_deps, public;
/* pg_index_deps--0.11.sql
 *
 * SQL edition of pg_stat_index_queries. No C code, so it installs on managed
 * Postgres (Amazon Aurora, RDS) as well as self-hosted servers.
 *
 *  - index_deps.plan_index_usage / index_dependents: which queries use each
 *    index, read from captured plan text (aurora_stat_plans on Aurora,
 *    pg_stat_plans when self-hosted). Approximate: counts calls per plan that
 *    names the index, not confirmed executions.
 *  - index_deps.index_query_stats: each (index, query) with the query's
 *    pg_stat_statements statistics, for debugging.
 *  - index_deps.index_usage: one row per index with its role (primary key,
 *    unique constraint, foreign keys that reference it, ...), a verdict and
 *    hints from the table and column statistics.
 *  - index_deps.index_table_stats / index_column_stats: the statistics the
 *    planner uses for each index (rows, size, writes, staleness; per key
 *    column distinct values, nulls, most common values, histogram).
 *  - index_deps.index_drop_impact(): hides an index with HypoPG and re-plans
 *    each dependent query with EXPLAIN (GENERIC_PLAN). Never drops anything
 *    and never executes a query. Needs PostgreSQL 16+ and HypoPG 1.4+.
 */


-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------

CREATE TABLE index_deps.config (
    key   text PRIMARY KEY,
    value text NOT NULL
);

-- plan_source: auto | aurora_stat_plans | pg_stat_plans | none | <table name>
-- A table name is for tests: it must have columns
-- (queryid bigint, planid bigint, calls bigint, plan_text text).
INSERT INTO index_deps.config VALUES ('plan_source', 'auto');


-- Roles without superuser read the plan_source setting through every view.
GRANT SELECT ON index_deps.config TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Objects of other extensions
-- ---------------------------------------------------------------------------

-- Schema-qualified name of function p_name(p_args) that belongs to
-- extension p_ext, or NULL. p_ext NULL: a function in pg_catalog or in any
-- extension. pg_catalog is checked by resolving the qualified name, not by
-- reading pg_proc: Aurora hides its built-in functions (aurora_stat_plans,
-- OID 9888 on 17.11) from pg_proc queries. Other extensions' objects are
-- called by this name, never through the caller's search_path, so a
-- same-named function in a schema earlier in it never runs. One the caller
-- may not use (no USAGE on its schema, no EXECUTE) counts as absent.
CREATE FUNCTION index_deps.ext_function(p_ext name, p_name name, p_args regtype[])
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(
        (SELECT format('pg_catalog.%I', p_name)
          WHERE p_ext IS NULL
            AND has_function_privilege(
                    to_regprocedure(format('pg_catalog.%I(%s)', p_name, array_to_string(p_args::text[], ', '))),
                    'EXECUTE')),
        (SELECT format('%I.%I', n.nspname, p.proname)
           FROM pg_proc p
           JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE p.proname = p_name
            AND p.proargtypes = array_to_string(p_args::oid[], ' ')::oidvector
            AND has_schema_privilege(n.oid, 'USAGE')
            AND has_function_privilege(p.oid, 'EXECUTE')
            AND EXISTS (SELECT 1
                          FROM pg_depend d
                          JOIN pg_extension e ON e.oid = d.refobjid
                         WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                           AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
                           AND (p_ext IS NULL OR e.extname = p_ext))
          ORDER BY n.nspname
          LIMIT 1))
$$;

-- Schema-qualified name of relation p_name that belongs to extension
-- p_ext, or NULL; also NULL when the caller may not read it (no USAGE on
-- its schema or no SELECT).
CREATE FUNCTION index_deps.ext_relation(p_ext name, p_name name)
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT format('%I.%I', n.nspname, c.relname)
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = c.oid
                      AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
      JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = p_ext
     WHERE c.relname = p_name
       AND has_schema_privilege(n.oid, 'USAGE')
       AND has_table_privilege(c.oid, 'SELECT')
     LIMIT 1
$$;

-- ---------------------------------------------------------------------------
-- Plan source adapter
-- ---------------------------------------------------------------------------

CREATE FUNCTION index_deps.resolved_plan_source()
RETURNS text
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    src text := coalesce((SELECT value FROM index_deps.config WHERE key = 'plan_source'), 'auto');
BEGIN
    IF src <> 'auto' THEN
        RETURN src;
    END IF;
    IF index_deps.ext_function(NULL, 'aurora_stat_plans', '{boolean}') IS NOT NULL THEN
        RETURN 'aurora_stat_plans';
    ELSIF index_deps.ext_function('pg_stat_plans', 'pg_stat_plans', '{boolean}') IS NOT NULL THEN
        RETURN 'pg_stat_plans';
    END IF;
    RETURN 'none';
END;
$$;

-- One row per (queryid, planid) in the current database, with plan text.
CREATE FUNCTION index_deps.plan_source()
RETURNS TABLE (queryid bigint, planid bigint, calls bigint, plan_text text, source text)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    src text := index_deps.resolved_plan_source();
    fn  text;
BEGIN
    IF src IN ('aurora_stat_plans', 'pg_stat_plans') THEN
        fn := index_deps.ext_function(CASE src WHEN 'pg_stat_plans' THEN 'pg_stat_plans' END,
                                      src, '{boolean}');
        IF fn IS NULL THEN
            RAISE EXCEPTION 'plan_source is % but %(boolean) is not installed', src, src;
        END IF;
    END IF;
    IF src = 'aurora_stat_plans' THEN
        -- Aurora PostgreSQL 14.10 / 15.5+; needs aurora_compute_plan_id = on.
        RETURN QUERY EXECUTE format($q$
            SELECT s.queryid::bigint, s.planid::bigint, sum(s.calls)::bigint,
                   max(s.explain_plan)::text, 'aurora_stat_plans'::text
              FROM %s(true) s
             WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
               AND s.explain_plan IS NOT NULL
             GROUP BY 1, 2 $q$, fn);
    ELSIF src = 'pg_stat_plans' THEN
        RETURN QUERY EXECUTE format($q$
            SELECT s.queryid::bigint, s.planid::bigint, sum(s.calls)::bigint,
                   max(s.plan)::text, 'pg_stat_plans'::text
              FROM %s(true) s
             WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
               AND s.plan IS NOT NULL
             GROUP BY 1, 2 $q$, fn);
    ELSIF src = 'none' THEN
        RETURN;
    ELSE
        RETURN QUERY EXECUTE format(
            'SELECT queryid::bigint, planid::bigint, calls::bigint, plan_text::text, %L::text FROM %s',
            'table:' || src, src::regclass);
    END IF;
END;
$$;

-- ---------------------------------------------------------------------------
-- Parse index usage out of plan text
-- ---------------------------------------------------------------------------

-- Strip surrounding double quotes from an identifier printed by EXPLAIN.
CREATE FUNCTION index_deps.unquote_ident(text)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT
AS $$ SELECT CASE WHEN left($1, 1) = '"' AND right($1, 1) = '"'
                  THEN replace(substr($1, 2, length($1) - 2), '""', '"')
                  ELSE $1 END $$;

-- What an index is for besides speeding up queries, and what dropping it
-- would break. index_role: primary key | unique constraint | exclusion
-- constraint | unique index | index. index_notes: foreign keys that
-- reference it, replica identity, clustered, invalid, partial, expression,
-- partitions, foreign keys on its own table that it supports. drop_blocker:
-- why DROP INDEX fails or changes behaviour (NULL when nothing but query
-- speed depends on it). An index that serves a foreign key's checks gets
-- a drop_blocker too: those checks run as nested statements, which are
-- often not recorded, and without the index every delete or key update on
-- the referenced table scans this one.
CREATE FUNCTION index_deps.index_role(
    p_index regclass,
    OUT index_role text,
    OUT index_notes text[],
    OUT drop_blocker text)
LANGUAGE sql STABLE
AS $$
    WITH ix AS (
        SELECT x.indexrelid, x.indrelid, x.indisunique, x.indisreplident, x.indisclustered,
               x.indisvalid, x.indpred, x.indexprs, i.relkind, i.relispartition,
               x.indkey, x.indnkeyatts,
               (SELECT ip.inhparent::regclass::text FROM pg_inherits ip
                 WHERE ip.inhrelid = x.indexrelid) AS parent_index,
               to_jsonb(x) ->> 'indnullsnotdistinct' AS nulls_not_distinct
          FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid
         WHERE x.indexrelid = p_index
    ),
    k AS (
        SELECT c.conname, c.contype, c.condeferrable
          FROM pg_constraint c, ix
         WHERE c.conindid = ix.indexrelid AND c.conrelid = ix.indrelid
           AND c.contype IN ('p', 'u', 'x')
         LIMIT 1
    ),
    fk AS (
        SELECT array_agg(format('referenced by foreign key %s on %s', f.conname, f.conrelid::regclass)
                         ORDER BY f.conrelid::regclass::text, f.conname) AS refs
          FROM pg_constraint f, ix
         WHERE f.contype = 'f' AND f.conindid = ix.indexrelid AND f.conparentid = 0
    ),
    -- Foreign keys on this index's table whose checks can use it: its
    -- leading key columns are the foreign key's columns (any order), or no
    -- index on the table is, and it starts with one of them.
    fkc AS (
        SELECT f.conname, f.conrelid, f.confrelid, f.conkey,
               (SELECT array_agg(a ORDER BY a) FROM unnest(f.conkey) a) AS cols
          FROM pg_constraint f, ix
         WHERE f.contype = 'f' AND f.conrelid = ix.indrelid
    ),
    sup AS (
        SELECT array_agg(format('supports foreign key %s on %s (checks on deletes and key updates in %s)',
                                fkc.conname, fkc.conrelid::regclass, fkc.confrelid::regclass)
                         ORDER BY fkc.conname) AS sups,
               string_agg(format('%s (to %s)', fkc.conname, fkc.confrelid::regclass), ', '
                          ORDER BY fkc.conname) AS sup_names
          FROM fkc, ix
         WHERE ix.indpred IS NULL AND ix.indisvalid
           AND ((SELECT array_agg(a ORDER BY a)
                   FROM unnest(ix.indkey::int2[]) WITH ORDINALITY u(a, n)
                  WHERE n <= least(cardinality(fkc.conkey), ix.indnkeyatts)) = fkc.cols
                OR (ix.indkey[0] = ANY (fkc.conkey)
                    AND NOT EXISTS (
                        SELECT 1 FROM pg_index o
                         WHERE o.indrelid = fkc.conrelid AND o.indpred IS NULL AND o.indisvalid
                           AND (SELECT array_agg(a ORDER BY a)
                                  FROM unnest(o.indkey::int2[]) WITH ORDINALITY u(a, n)
                                 WHERE n <= least(cardinality(fkc.conkey), o.indnkeyatts)) = fkc.cols)))
    ),
    r AS (
        SELECT ix.indexrelid, ix.indrelid, ix.indisunique, ix.indisreplident, ix.indisclustered,
               ix.indisvalid, ix.indpred, ix.indexprs, ix.relkind, ix.relispartition,
               ix.parent_index, ix.nulls_not_distinct,
               k.conname, k.contype, k.condeferrable, fk.refs, sup.sups, sup.sup_names,
               CASE k.contype WHEN 'p' THEN 'primary key'
                              WHEN 'u' THEN 'unique constraint'
                              WHEN 'x' THEN 'exclusion constraint'
                              ELSE CASE WHEN ix.indisunique THEN 'unique index' ELSE 'index' END
               END AS role
          FROM ix LEFT JOIN k ON true LEFT JOIN fk ON true LEFT JOIN sup ON true
    )
    SELECT r.role,
           array_remove(ARRAY[
               CASE WHEN r.condeferrable THEN 'deferrable constraint' END,
               CASE WHEN r.nulls_not_distinct = 'true' THEN 'nulls not distinct' END,
               CASE WHEN r.indisreplident THEN 'replica identity' END,
               CASE WHEN r.indisclustered THEN 'clustered (CLUSTER uses it)' END,
               CASE WHEN NOT r.indisvalid THEN 'invalid: the planner never uses it (failed CREATE INDEX CONCURRENTLY?)' END,
               CASE WHEN r.indpred IS NOT NULL THEN 'partial: WHERE ' || pg_get_expr(r.indpred, r.indrelid) END,
               CASE WHEN r.indexprs IS NOT NULL THEN 'expression index' END,
               CASE WHEN r.relkind = 'I' THEN 'partitioned index (one index per partition)' END,
               CASE WHEN r.relispartition THEN 'partition of index ' || r.parent_index END
           ]::text[], NULL) || coalesce(r.refs, '{}') || coalesce(r.sups, '{}'),
           nullif(concat_ws('; ',
               CASE WHEN r.contype IS NOT NULL
                    THEN format('enforces %s %s: DROP INDEX fails, dropping the constraint removes the guarantee',
                                r.role, r.conname) END,
               CASE WHEN r.contype IS NULL AND r.indisunique
                    THEN 'enforces uniqueness: dropping it allows duplicates' END,
               CASE WHEN r.refs IS NOT NULL
                    THEN 'foreign keys depend on it: ' || array_to_string(r.refs, ', ') END,
               CASE WHEN r.sup_names IS NOT NULL
                    THEN 'foreign-key checks use it: ' || r.sup_names
                         || '; without it each delete or key update on the referenced table scans this one'
                         || ' (these checks are nested statements, recorded only when nested statements are tracked)' END,
               CASE WHEN r.indisreplident
                    THEN 'replica identity: logical replication and CDC use it' END,
               CASE WHEN r.relispartition
                    THEN 'attached to partitioned index ' || r.parent_index || ': drop that instead' END
           ), '')
      FROM r
$$;

-- Every index reference found in every captured plan.
-- Handles: Index Scan [Backward] using IDX on TBL, Index Only Scan [Backward]
-- using IDX on TBL, Bitmap Index Scan on IDX. Plans in text format.
CREATE VIEW index_deps.plan_index_usage AS
SELECT DISTINCT
       p.queryid,
       p.planid,
       p.calls,
       p.source,
       CASE m[1] WHEN 'Index Only Scan' THEN 'index_only'
                 WHEN 'Index Scan' THEN 'index'
                 ELSE 'bitmap' END                      AS scan_type,
       index_deps.unquote_ident(m[2])                   AS index_name,
       index_deps.unquote_ident(nullif(m[3], ''))       AS table_name,
       p.plan_text
  FROM index_deps.plan_source() p,
       LATERAL regexp_matches(
           p.plan_text,
           '(Index Only Scan|Index Scan|Bitmap Index Scan)(?: Backward)? (?:using|on) ("(?:[^"]|"")+"|[^[:space:]]+)(?: on ("(?:[^"]|"")+"|[^[:space:]]+))?',
           'g') AS m;

-- Index names in captured plans that no longer resolve to any index:
-- renamed or dropped since the plan was captured. table_hint is the table
-- the plan names next to it (resolved, when it exists).
CREATE VIEW index_deps.unresolved_plan_indexes AS
SELECT u.queryid, u.planid, u.calls, u.scan_type, u.index_name,
       coalesce(u.table_name,
                index_deps.unquote_ident((regexp_match(u.plan_text, 'Bitmap Heap Scan on ("(?:[^"]|"")+"|[^[:space:]]+)'))[1])
       ) AS table_hint,
       u.source
  FROM index_deps.plan_index_usage u
 WHERE NOT EXISTS (SELECT 1 FROM pg_class i
                    WHERE i.relname = u.index_name AND i.relkind IN ('i', 'I'))
   AND u.index_name !~ '^<[0-9]+>';   -- HypoPG hypothetical indexes

-- Resolve index names to OIDs in the current database.
-- EXPLAIN prints unqualified names, so the same name in two schemas is
-- ambiguous; such rows have ambiguous = true and one row per candidate.
CREATE VIEW index_deps.index_dependents AS
WITH usage AS (
    SELECT u.queryid, u.planid, u.calls, u.source, u.scan_type, u.index_name,
           coalesce(u.table_name,
                    -- Bitmap Index Scan lines don't name the table; take it
                    -- from the plan's Bitmap Heap Scan line when there is one.
                    (regexp_match(u.plan_text, 'Bitmap Heap Scan on ("(?:[^"]|"")+"|[^[:space:]]+)'))[1]
           ) AS table_hint
      FROM index_deps.plan_index_usage u
),
candidates AS (
    SELECT u.queryid, u.planid, u.calls, u.source, u.scan_type, u.index_name, u.table_hint,
           i.oid AS indexrelid, n.nspname AS schemaname, t.relname AS tablename,
           count(*) OVER (PARTITION BY u.queryid, u.planid, u.index_name) AS n_candidates
      FROM usage u
      JOIN pg_class i ON i.relname = u.index_name AND i.relkind IN ('i', 'I')
      JOIN pg_index x ON x.indexrelid = i.oid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
     WHERE u.table_hint IS NULL
        OR t.relname = index_deps.unquote_ident(u.table_hint)
)
SELECT schemaname,
       tablename,
       index_name           AS indexname,
       indexrelid,
       queryid,
       count(DISTINCT planid) AS plans,
       sum(calls)::bigint   AS calls,
       string_agg(DISTINCT scan_type, ',') AS scan_types,
       bool_or(n_candidates > 1) AS ambiguous,
       min(source)          AS source,
       (SELECT r.index_role FROM index_deps.index_role(indexrelid) r) AS index_role
  FROM candidates
 GROUP BY schemaname, tablename, index_name, indexrelid, queryid;

-- One row per index: the table it sits on (summed over the leaf partitions
-- of a partitioned table) and the index's own scan counters.
-- table_rows_est is the planner's estimate from the last VACUUM/ANALYZE
-- (NULL if never analyzed). Counters are since the last statistics reset
-- and per instance.
CREATE VIEW index_deps.index_table_stats AS
WITH idx AS (
    SELECT n.nspname AS schemaname, t.relname AS tablename, i.relname AS indexname,
           x.indexrelid, x.indrelid, x.indisunique, x.indpred IS NOT NULL AS is_partial,
           x.indnkeyatts, x.indkey::int2[] AS indkey
      FROM pg_index x
      JOIN pg_class i ON i.oid = x.indexrelid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'index_deps')
       AND n.nspname NOT LIKE 'pg_toast%'
),
tbl AS (
    SELECT idx.indexrelid,
           sum(c.reltuples) FILTER (WHERE c.reltuples >= 0) AS rows_est,
           bool_or(c.reltuples < 0) AS has_unanalyzed_part,
           sum(c.relpages)::bigint AS pages,
           sum(pg_relation_size(c.oid))::bigint AS table_bytes,
           sum(s.n_live_tup)::bigint AS n_live_tup,
           sum(s.n_dead_tup)::bigint AS n_dead_tup,
           sum(s.n_tup_ins)::bigint AS inserts,
           sum(s.n_tup_upd)::bigint AS updates,
           sum(s.n_tup_hot_upd)::bigint AS hot_updates,
           sum(s.n_tup_del)::bigint AS deletes,
           sum(s.seq_scan)::bigint AS seq_scan,
           sum(s.seq_tup_read)::bigint AS seq_tup_read,
           sum(s.idx_scan)::bigint AS table_idx_scan,
           max(greatest(s.last_analyze, s.last_autoanalyze)) AS last_analyzed,
           sum(s.n_mod_since_analyze)::bigint AS n_mod_since_analyze,
           -- Same rule as autovacuum's analyze trigger (50 rows + 10%), per partition.
           bool_or(greatest(s.last_analyze, s.last_autoanalyze) IS NULL
                   OR s.n_mod_since_analyze > 50 + 0.1 * greatest(c.reltuples, 0)) AS stats_stale
      FROM idx
      -- Leaf partitions; pg_partition_tree() returns nothing for a table
      -- outside any partition tree, so fall back to the table itself.
      CROSS JOIN LATERAL (SELECT p.relid FROM pg_partition_tree(idx.indrelid) p WHERE p.isleaf
                          UNION ALL
                          SELECT idx.indrelid WHERE NOT EXISTS (SELECT 1 FROM pg_partition_tree(idx.indrelid))) l
      JOIN pg_class c ON c.oid = l.relid
      LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
     GROUP BY idx.indexrelid
),
ist AS (
    SELECT idx.indexrelid,
           sum(pg_relation_size(p.relid))::bigint AS index_bytes,
           sum(si.idx_scan)::bigint AS idx_scan,
           sum(si.idx_tup_read)::bigint AS idx_tup_read,
           sum(si.idx_tup_fetch)::bigint AS idx_tup_fetch,
           -- last_idx_scan exists from PG 16; read through jsonb so 15 works too.
           max((to_jsonb(si) ->> 'last_idx_scan')::timestamptz) AS last_idx_scan
      FROM idx
      CROSS JOIN LATERAL (SELECT p.relid FROM pg_partition_tree(idx.indexrelid) p
                          UNION ALL
                          SELECT idx.indexrelid WHERE NOT EXISTS (SELECT 1 FROM pg_partition_tree(idx.indexrelid))) p
      LEFT JOIN pg_stat_user_indexes si ON si.indexrelid = p.relid
     GROUP BY idx.indexrelid
),
ext AS (
    SELECT idx.indexrelid,
           array_agg(DISTINCT e.stxname::text ORDER BY e.stxname::text) AS extended_stats
      FROM idx
      JOIN pg_statistic_ext e ON e.stxrelid = idx.indrelid
     WHERE (SELECT count(*) FROM unnest(e.stxkeys::int2[]) AS k(attnum)
             WHERE k.attnum = ANY (idx.indkey[0:idx.indnkeyatts - 1])) >= 2
     GROUP BY idx.indexrelid
)
SELECT idx.schemaname, idx.tablename, idx.indexname, idx.indexrelid,
       idx.indisunique AS is_unique, idx.is_partial,
       idx.indnkeyatts AS key_columns,
       CASE WHEN tbl.has_unanalyzed_part THEN NULL ELSE tbl.rows_est END AS table_rows_est,
       tbl.pages AS table_pages, tbl.table_bytes, ist.index_bytes,
       round(100.0 * ist.index_bytes / nullif(tbl.table_bytes, 0), 1) AS index_to_table_pct,
       tbl.n_live_tup, tbl.n_dead_tup,
       round(100.0 * tbl.n_dead_tup / nullif(tbl.n_live_tup + tbl.n_dead_tup, 0), 1) AS dead_pct,
       tbl.inserts, tbl.updates, tbl.hot_updates, tbl.deletes,
       round(100.0 * tbl.hot_updates / nullif(tbl.updates, 0), 1) AS hot_update_pct,
       tbl.seq_scan, tbl.seq_tup_read, tbl.table_idx_scan,
       ist.idx_scan, ist.idx_tup_read, ist.idx_tup_fetch, ist.last_idx_scan,
       tbl.last_analyzed, tbl.n_mod_since_analyze, coalesce(tbl.stats_stale, true) AS stats_stale,
       -- Only when the size is known (a never-vacuumed, never-analyzed table has none).
       coalesce(NOT tbl.has_unanalyzed_part AND (tbl.rows_est < 1000 OR tbl.pages < 8), false) AS small_table,
       coalesce(ext.extended_stats, '{}') AS extended_stats
  FROM idx
  LEFT JOIN tbl ON tbl.indexrelid = idx.indexrelid
  LEFT JOIN ist ON ist.indexrelid = idx.indexrelid
  LEFT JOIN ext ON ext.indexrelid = idx.indexrelid;

-- One row per index key column (INCLUDE columns left out) with the
-- planner's statistics from pg_stats. Expression columns use the statistics
-- ANALYZE keeps for the index itself. Columns the caller can't SELECT, or
-- tables never analyzed, have has_stats = false. All values are estimates
-- from the ANALYZE sample.
CREATE VIEW index_deps.index_column_stats AS
WITH idx AS (
    SELECT n.nspname AS schemaname, t.relname AS tablename, i.relname AS indexname,
           x.indexrelid, x.indrelid, x.indnkeyatts, x.indkey::int2[] AS indkey,
           t.relkind = 'p' AS partitioned,
           (SELECT sum(c.reltuples) FILTER (WHERE c.reltuples >= 0)
              FROM (SELECT p.relid FROM pg_partition_tree(x.indrelid) p WHERE p.isleaf
                    UNION ALL
                    SELECT x.indrelid WHERE NOT EXISTS (SELECT 1 FROM pg_partition_tree(x.indrelid))) l
              JOIN pg_class c ON c.oid = l.relid) AS rows_est
      FROM pg_index x
      JOIN pg_class i ON i.oid = x.indexrelid
      JOIN pg_class t ON t.oid = x.indrelid
      JOIN pg_namespace n ON n.oid = i.relnamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'index_deps')
       AND n.nspname NOT LIKE 'pg_toast%'
),
col AS (
    SELECT idx.schemaname, idx.tablename, idx.indexname, idx.indexrelid, idx.rows_est,
           k.pos AS key_position,
           idx.indkey[k.pos - 1] = 0 AS is_expression,
           CASE WHEN idx.indkey[k.pos - 1] = 0 THEN pg_get_indexdef(idx.indexrelid, k.pos, true)
                ELSE ta.attname::text END AS column_expr,
           coalesce(st.null_frac, se.null_frac) AS null_frac,
           coalesce(st.avg_width, se.avg_width) AS avg_width,
           coalesce(st.n_distinct, se.n_distinct) AS n_distinct,
           coalesce(st.most_common_vals, se.most_common_vals)::text::text[] AS mcv,
           coalesce(st.most_common_freqs, se.most_common_freqs) AS mcf,
           coalesce(st.histogram_bounds, se.histogram_bounds)::text::text[] AS hist,
           coalesce(st.correlation, se.correlation) AS correlation,
           (st.attname IS NOT NULL OR se.attname IS NOT NULL) AS has_stats
      FROM idx
      CROSS JOIN LATERAL generate_series(1, idx.indnkeyatts) AS k(pos)
      JOIN pg_attribute ia ON ia.attrelid = idx.indexrelid AND ia.attnum = k.pos
      LEFT JOIN pg_attribute ta ON ta.attrelid = idx.indrelid AND ta.attnum = idx.indkey[k.pos - 1]
                               AND idx.indkey[k.pos - 1] <> 0
      LEFT JOIN pg_stats st ON idx.indkey[k.pos - 1] <> 0
                           AND st.schemaname = idx.schemaname AND st.tablename = idx.tablename
                           AND st.attname = ta.attname AND st.inherited = idx.partitioned
      LEFT JOIN pg_stats se ON idx.indkey[k.pos - 1] = 0
                           AND se.schemaname = idx.schemaname AND se.tablename = idx.indexname
                           AND se.attname = ia.attname
),
calc AS (
    SELECT col.schemaname, col.tablename, col.indexname, col.indexrelid, col.key_position,
           col.column_expr, col.is_expression, col.has_stats, col.null_frac, col.avg_width,
           col.n_distinct, col.mcv, col.mcf, col.hist, col.correlation,
           CASE WHEN col.n_distinct > 0 THEN col.n_distinct
                WHEN col.n_distinct < 0 THEN -col.n_distinct * col.rows_est END AS distinct_est,
           col.rows_est
      FROM col
)
SELECT schemaname, tablename, indexname, indexrelid, key_position, column_expr, is_expression,
       has_stats, null_frac, avg_width, n_distinct,
       round(distinct_est::numeric) AS distinct_est,
       round((rows_est * (1 - null_frac) / nullif(distinct_est, 0))::numeric, 1) AS rows_per_value_est,
       round(((1 - null_frac) / nullif(distinct_est, 0))::numeric, 6) AS equality_selectivity_est,
       mcv[1:5] AS most_common_vals,
       mcf[1:5] AS most_common_freqs,
       round((SELECT sum(f) FROM unnest(mcf) AS u(f))::numeric, 4) AS mcv_total_freq,
       mcf[1] AS top_value_freq,
       -- Skewed: the most common value covers at least 10% of the rows and
       -- either 5 times the average share of a value or 10 times the share
       -- of the rarest common value (with few distinct values the average
       -- is large, e.g. 95/4.5/0.5% over 3 values).
       coalesce(mcf[1] >= 0.10
                AND (mcf[1] > 5 * (1 - null_frac) / nullif(distinct_est, 0)
                     OR mcf[1] >= 10 * mcf[cardinality(mcf)]), false) AS skewed,
       greatest(cardinality(hist) - 1, 0) AS histogram_buckets,
       correlation
  FROM calc;

-- Plain-language hints from the statistics above, for one index.
CREATE FUNCTION index_deps.index_hints(p_index regclass)
RETURNS text[]
LANGUAGE sql STABLE
AS $$
    SELECT array_remove(ARRAY[
        CASE WHEN ts.small_table
             THEN format('tiny table (~%s rows in %s %s): the planner may prefer a sequential scan anyway',
                         coalesce(ts.table_rows_est::bigint::text, '?'), ts.table_pages,
                         CASE WHEN ts.table_pages = 1 THEN 'page' ELSE 'pages' END) END,
        CASE WHEN ts.stats_stale AND ts.last_analyzed IS NULL
             THEN 'table never analyzed: planner estimates and these hints are guesses; run ANALYZE'
             WHEN ts.stats_stale
             THEN format('statistics stale: %s rows changed since the last analyze; run ANALYZE before deciding',
                         ts.n_mod_since_analyze) END,
        CASE WHEN cs.has_stats AND cs.distinct_est <= 10 AND NOT ts.is_unique AND NOT cs.skewed
             THEN format('leading column %s has only ~%s distinct values: an equality lookup returns ~%s%% of the table, so the planner rarely uses this index for it',
                         cs.column_expr, cs.distinct_est, round(100 * cs.equality_selectivity_est, 1)) END,
        CASE WHEN cs.skewed
             THEN format('leading column %s is skewed (top value %s%% of rows): the index helps queries on rare values only',
                         cs.column_expr, round((100 * cs.top_value_freq)::numeric, 1)) END,
        CASE WHEN cs.null_frac >= 0.5 AND NOT ts.is_partial
             THEN format('leading column %s is %s%% NULL: a partial index WHERE %s IS NOT NULL would be smaller',
                         cs.column_expr, round((100 * cs.null_frac)::numeric), cs.column_expr) END,
        CASE WHEN ts.key_columns >= 2 AND cardinality(ts.extended_stats) = 0
             THEN 'multicolumn index without extended statistics on its columns: the planner assumes they are independent (CREATE STATISTICS can help)' END,
        -- Maintained but never read: every write pays for it, no query gains.
        CASE WHEN coalesce(ts.idx_scan, 0) = 0
              AND coalesce(ts.inserts, 0) + coalesce(ts.updates, 0) - coalesce(ts.hot_updates, 0) > 0
             THEN format('write cost without reads: not scanned since the statistics reset, but maintained on %s inserts and %s non-HOT updates%s',
                         coalesce(ts.inserts, 0), coalesce(ts.updates, 0) - coalesce(ts.hot_updates, 0),
                         CASE WHEN ts.updates > 0 THEN format(' (%s%% of updates were HOT)', ts.hot_update_pct) ELSE '' END) END
    ]::text[], NULL)
      FROM index_deps.index_table_stats ts
      LEFT JOIN index_deps.index_column_stats cs ON cs.indexrelid = ts.indexrelid AND cs.key_position = 1
     WHERE ts.indexrelid = p_index
$$;

GRANT SELECT ON index_deps.index_table_stats, index_deps.index_column_stats TO PUBLIC;

-- Built-in scan evidence can cover gaps in the captured plans.
-- User indexes that no captured plan references. Only as good as the plan
-- source: queries without a captured plan, or evicted from
-- pg_stat_statements, are invisible. Excludes PK, unique and constraint indexes.
-- Also leaves out indexes on a table whose captured plans name an index
-- that no longer exists (renamed or dropped): it may be one of these.
-- With no plan source (plan_source = none, e.g. RDS) it returns no rows:
-- nothing is known about any index, so nothing is reported as unused.
-- Partitioned tables: one row per partitioned (parent) index, which counts
-- as referenced when any index in its partition tree is; index_bytes is the
-- whole tree. Attached partition indexes aren't listed on their own.
CREATE VIEW index_deps.index_no_dependents AS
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

-- One row per index (partition indexes folded into their parent): its role,
-- how many captured queries used it, and a verdict.
CREATE VIEW index_deps.index_usage AS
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

GRANT SELECT ON index_deps.unresolved_plan_indexes, index_deps.index_usage TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Drop-impact check
-- ---------------------------------------------------------------------------

-- Shape of a JSON plan: node types and index names in tree order, no costs.
CREATE FUNCTION index_deps.plan_shape(p_plan jsonb)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT
AS $$
    SELECT string_agg(coalesce(v->>'Node Type', '') ||
                      coalesce(' using ' || (v->>'Index Name'), '') ||
                      coalesce(' on ' || (v->>'Relation Name'), ''), ' > ')
      FROM jsonb_path_query(p_plan, 'strict $.**') AS v
     WHERE jsonb_typeof(v) = 'object' AND v ? 'Node Type'
$$;

-- Turn a pg_stat_statements query text into something EXPLAIN accepts:
--  - PREPARE name(types) AS <query>: keep <query>, cast $n to the declared
--    types.
--  - Typed literals: pg_stat_statements turns interval '1 day' into
--    interval $4, which doesn't parse; rewrite it as $4::interval. Only a
--    word that names a type (and isn't a reserved keyword such as AND) is
--    rewritten.
CREATE FUNCTION index_deps.explainable_query(p_query text)
RETURNS text
LANGUAGE plpgsql STABLE STRICT
AS $$
DECLARE
    q      text := p_query;
    m      text[];
    types  text[] := '{}';
    cur    text := '';
    depth  int := 0;
    ch     text;
    w      text;
    i      int;
BEGIN
    -- Leading /* ... */ and -- comments (not nested).
    q := regexp_replace(q, '^(\s*(/\*([^*]|\*+[^*/])*\*+/|--[^\n]*(\n|$)))+\s*', '');

    m := regexp_match(q, '^\s*PREPARE\s+(?:"(?:[^"]|"")+"|[[:alnum:]_]+)\s*(?:\(((?:[^()]|\([^()]*\))*)\))?\s+AS\s+(.*)$', 'is');
    IF m IS NOT NULL THEN
        q := m[2];
        -- Split the declared types on top-level commas (numeric(10,2) is one type).
        IF m[1] IS NOT NULL THEN
            FOR i IN 1 .. length(m[1]) LOOP
                ch := substr(m[1], i, 1);
                IF ch = '(' THEN depth := depth + 1;
                ELSIF ch = ')' THEN depth := depth - 1;
                END IF;
                IF ch = ',' AND depth = 0 THEN
                    types := types || btrim(cur);
                    cur := '';
                ELSE
                    cur := cur || ch;
                END IF;
            END LOOP;
            types := types || btrim(cur);
        END IF;
    END IF;

    -- Multi-word type names first, then single words.
    q := regexp_replace(q, '\m(timestamp|time)\s+(with|without)\s+time\s+zone\s+\$([0-9]+)',
                        '$\3::\1 \2 time zone', 'gi');
    q := regexp_replace(q, '\m(double)\s+precision\s+\$([0-9]+)', '$\2::double precision', 'gi');
    q := regexp_replace(q, '\m(character|bit)\s+varying\s+\$([0-9]+)', '$\2::\1 varying', 'gi');
    FOR w IN SELECT DISTINCT lower(x[1])
               FROM regexp_matches(q, '\m([[:alpha:]_][[:alnum:]_]*)\s+\$[0-9]+', 'g') AS x
    LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM pg_get_keywords() k
                               WHERE k.word = w AND k.catcode IN ('R', 'T'));
        BEGIN
            CONTINUE WHEN to_regtype(w) IS NULL;
        EXCEPTION WHEN OTHERS THEN
            CONTINUE;
        END;
        q := regexp_replace(q, '\m' || w || '\s+\$([0-9]+)', '$\1::' || w, 'gi');
    END LOOP;

    -- Declared PREPARE types last, so $1::declared binds to the parameter.
    FOR i IN 1 .. coalesce(array_length(types, 1), 0) LOOP
        CONTINUE WHEN types[i] = '';
        q := regexp_replace(q, '\$' || i || '(?![0-9])', '$' || i || '::' || types[i], 'g');
    END LOOP;
    RETURN q;
END;
$$;

-- True for a statement that contains a query which may use an index, but
-- that index_drop_impact can't compare: DECLARE CURSOR, COPY (query),
-- CREATE TABLE AS, SELECT INTO, CREATE and REFRESH MATERIALIZED VIEW,
-- EXPLAIN, CALL and DO. Only looks at the text. Comments, strings and
-- parentheses are blanked first (a quoted name leaves one "), so that AS and
-- INTO are found as keywords only.
CREATE FUNCTION index_deps.contains_query(p_query text)
RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT
AS $$
DECLARE
    q     text;
    prev  text;
BEGIN
    q := pg_catalog.regexp_replace(p_query,
             '\m[eE]''(?:[^''\\]|\\.|'''')*''|''(?:[^'']|'''')*''|(")(?:[^"]|"")*"|/\*(?:[^*]|\*+[^*/])*\*+/|--[^\n]*',
             ' \1 ', 'g');

    IF q ~* '^\s*(explain|call|do|declare)\M'
       OR q ~* '^\s*copy\s*\('
       OR q ~* '^\s*(create|refresh)\s+materialized\s+view\M' THEN
        RETURN true;
    END IF;
    IF q !~* '^\s*(create|select|with)\M' THEN
        RETURN false;
    END IF;

    LOOP
        prev := q;
        q := pg_catalog.regexp_replace(q, '\([^()]*\)', ' ', 'g');
        EXIT WHEN q = prev;
    END LOOP;
    -- AS and INTO used as names: "s.as", "SELECT a AS into".
    q := pg_catalog.regexp_replace(q, '\.\s*(as|into)\M|\mas\s+into\M', ' ', 'gi');

    IF q ~* '^\s*create\M' THEN
        RETURN q ~* '^\s*create\s+((global|local)\s+)?((temp|temporary|unlogged)\s+)?table\M.*\mas\M';
    END IF;
    -- SELECT INTO, but not WITH ... INSERT INTO or MERGE INTO.
    RETURN pg_catalog.regexp_replace(q, '\m(insert|merge)\s+into\M', ' ', 'gi') ~* '\minto\M';
END;
$$;

-- Planning a query runs IMMUTABLE functions in it that have constant
-- arguments, with the caller's privileges. So a query is planned only when
-- a role that has the caller's privileges (the caller, a superuser, a member
-- of the caller's role) recorded it, unless p_trust_other_roles. SET ROLE
-- would not help: code in the query can RESET ROLE through a VOLATILE call.
-- Names in this function resolve in pg_catalog and, for other extensions,
-- their own schema; the caller's search_path applies only to the query
-- text being explained.
CREATE FUNCTION index_deps.index_drop_impact(
    p_index             regclass,
    p_include_dml       boolean DEFAULT false,
    p_timeout_ms        integer DEFAULT 30000,
    p_max_queries       integer DEFAULT 50,
    p_trust_other_roles boolean DEFAULT false)
RETURNS TABLE (
    queryid          bigint,
    calls            bigint,
    cost_with        float8,
    cost_without     float8,
    cost_ratio       numeric,
    uses_index_now   boolean,
    uses_index_after boolean,
    plan_changed     boolean,
    shape_with       text,
    shape_without    text,
    note             text,
    query            text,
    drop_blocker     text)
LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
    v_path         text := pg_catalog.current_setting('search_path');
    v_index_label  text := p_index::text;
    v_index_name   text;
    v_table_name   text;
    v_pred         text;
    v_pred_const   boolean;
    v_blocker      text;
    v_stats_note   text;
    v_hidden       boolean := false;
    v_prehidden    boolean;
    v_ok           boolean;
    v_source       text;
    v_cands        jsonb;
    v_start        timestamptz := pg_catalog.clock_timestamp();
    v_hide         text;
    v_unhide       text;
    v_hidden_list  text;
    v_pgss         text;
    v_siq          text;
    v_explain      text;
    r              record;
    j_with         jsonb;
    j_without      jsonb;
    v_sql          text;
BEGIN
    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

    IF current_setting('server_version_num')::int < 160000 THEN
        RAISE EXCEPTION 'index_drop_impact needs PostgreSQL 16 or later (EXPLAIN GENERIC_PLAN)';
    END IF;
    v_hide := index_deps.ext_function('hypopg', 'hypopg_hide_index', '{oid}');
    v_unhide := index_deps.ext_function('hypopg', 'hypopg_unhide_index', '{oid}');
    v_hidden_list := index_deps.ext_function('hypopg', 'hypopg_hidden_indexes', '{}');
    -- Checked before format(): it turns NULL into '', and "SELECT ($1)"
    -- would run without hiding anything.
    IF v_hide IS NULL OR v_unhide IS NULL OR v_hidden_list IS NULL THEN
        RAISE EXCEPTION 'HypoPG 1.4 or later is required'
            USING HINT = 'CREATE EXTENSION hypopg; this role also needs USAGE on its schema and EXECUTE on its functions';
    END IF;
    v_hide := format('SELECT %s($1)', v_hide);
    v_unhide := format('SELECT %s($1)', v_unhide);
    v_pgss := index_deps.ext_relation('pg_stat_statements', 'pg_stat_statements');
    IF v_pgss IS NULL THEN
        RAISE EXCEPTION 'pg_stat_statements is required (it provides the query text)';
    END IF;
    v_siq := index_deps.ext_relation('pg_stat_index_queries', 'pg_stat_index_queries');

    -- A partial index whose predicate compares to a constant can't be
    -- matched by a generic plan once pg_stat_statements has replaced the
    -- query's constants with $n. Constant-free predicates (IS NULL) can.
    SELECT ic.relname, tc.relname, pg_get_expr(x.indpred, x.indrelid),
           coalesce(x.indpred::text LIKE '%{CONST %', false)
      INTO v_index_name, v_table_name, v_pred, v_pred_const
      FROM pg_index x
      JOIN pg_class ic ON ic.oid = x.indexrelid
      JOIN pg_class tc ON tc.oid = x.indrelid
     WHERE x.indexrelid = p_index;
    IF NOT FOUND THEN
        RAISE EXCEPTION '% is not an index', v_index_label;
    END IF;
    -- Hidden already in this session (hypopg_hide_index): there is no plan
    -- with the index to compare, and unhiding it afterwards would change
    -- the caller's session. Nothing is compared and it stays hidden.
    EXECUTE format('SELECT $1 IN (SELECT h.indexid FROM %s() h)', v_hidden_list)
       INTO v_prehidden USING p_index::oid;
    -- These print relation names as the caller would see them.
    PERFORM pg_catalog.set_config('search_path', v_path, true);
    SELECT ir.drop_blocker INTO v_blocker FROM index_deps.index_role(p_index) ir;
    -- Estimates are only as good as the table's statistics (T08).
    SELECT string_agg(h, '; ') INTO v_stats_note
      FROM unnest(index_deps.index_hints(p_index)) AS h
     WHERE h LIKE 'statistics stale%' OR h LIKE 'table never analyzed%';
    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

    -- Candidate queries, best source first. Kept in a variable, not a temp
    -- table, so the function runs in read-only transactions.
    IF v_siq IS NOT NULL THEN
        v_source := 'pg_stat_index_queries';
        EXECUTE format($q$
            SELECT jsonb_agg(jsonb_build_array(c.queryid, c.calls))
              FROM (SELECT s.queryid, sum(s.calls_executed) AS calls
                      FROM %s s
                     WHERE s.indexrelid = $1
                       AND s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
                     GROUP BY 1) c $q$, v_siq) INTO v_cands USING p_index::oid;
    END IF;

    IF v_cands IS NULL AND index_deps.resolved_plan_source() <> 'none' THEN
        v_source := 'captured plans';
        SELECT jsonb_agg(jsonb_build_array(c.queryid, c.calls)) INTO v_cands
          FROM (SELECT d.queryid, sum(d.calls) AS calls
                  FROM index_deps.index_dependents d
                 WHERE d.indexrelid = p_index::oid
                 GROUP BY 1) c;
    END IF;

    IF v_cands IS NULL THEN
        -- Fallback: every statement whose text mentions the table.
        v_source := 'query text mentions table';
        EXECUTE format($q$
            SELECT jsonb_agg(jsonb_build_array(c.queryid, c.calls))
              FROM (SELECT s.queryid, sum(s.calls) AS calls
                      FROM %s s
                     WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
                       AND s.query ~* ('\m' || $1 || '\M')
                     GROUP BY 1) c $q$, v_pgss) INTO v_cands USING v_table_name;
    ELSE
        -- Recorded dependents leave out the query inside COPY (query),
        -- CREATE TABLE AS and the like: it is nested, or its plan is not
        -- captured. Add those statements when their text mentions the table.
        -- Not DECLARE with the native extension, which records a cursor's
        -- query under the plain query's ID, and not this function's own
        -- EXPLAINs.
        EXECUTE format($q$
            SELECT $2 || coalesce(jsonb_agg(jsonb_build_array(c.queryid, c.calls)), '[]')
              FROM (SELECT s.queryid, sum(s.calls) AS calls
                      FROM %s s
                     WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
                       AND s.query ~* ('\m' || $1 || '\M')
                       AND NOT starts_with(s.query, 'EXPLAIN (GENERIC_PLAN, FORMAT JSON) ')
                       AND index_deps.contains_query(s.query)
                       AND NOT ($3 AND regexp_replace(s.query,
                                '^(\s*(/\*([^*]|\*+[^*/])*\*+/|--[^\n]*(\n|$)))+\s*', '') ~* '^\s*declare\M')
                       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($2) AS e(v)
                                        WHERE (e.v ->> 0)::bigint = s.queryid)
                     GROUP BY 1) c $q$, v_pgss)
           INTO v_cands USING v_table_name, v_cands, v_source = 'pg_stat_index_queries';
    END IF;

    -- trusted: some role that recorded the query has the caller's
    -- privileges (pg_has_role USAGE; true for superusers). Dropped roles
    -- don't count. The text is one that such a role recorded when there is
    -- one (texts of one query ID can differ in comments).
    -- kind: "compare" statements are planned or shown as skipped, up to
    -- p_max_queries. Dependents that can't be compared are always listed:
    -- "contains query" (contains_query()) and "no text" (not in
    -- pg_stat_statements: evicted, reset, or the inner query of a cursor).
    -- "omit" statements are only counted: other utility statements, and
    -- this function's own EXPLAINs (pg_stat_statements.track = all).
    FOR r IN EXECUTE format($q$
        WITH candidates AS (
            SELECT t.queryid, t.calls, coalesce(t.trusted_query, t.any_query) AS query,
                   t.trusted_query IS NOT NULL AS trusted, t.roles
          FROM (SELECT (c.e ->> 0)::bigint AS queryid, (c.e ->> 1)::bigint AS calls,
                       max(s.query) FILTER (WHERE CASE WHEN ro.oid IS NOT NULL
                                                       THEN pg_has_role(s.userid, current_user, 'USAGE')
                                                       ELSE false END) AS trusted_query,
                       max(s.query) AS any_query,
                       string_agg(DISTINCT coalesce(ro.rolname::text, s.userid::text), ', ') AS roles
                  FROM jsonb_array_elements(coalesce($2, '[]')) AS c(e)
                  LEFT JOIN %s s
                    ON s.queryid = (c.e ->> 0)::bigint
                   AND s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
                  LEFT JOIN pg_roles ro ON ro.oid = s.userid
                 GROUP BY 1, 2) t
        ), classified AS (
            SELECT c.queryid, c.calls, c.query, c.trusted, c.roles,
                   CASE WHEN c.query IS NULL THEN 'no text'
                        WHEN starts_with(c.query, 'EXPLAIN (GENERIC_PLAN, FORMAT JSON) ') THEN 'omit'
                        WHEN index_deps.contains_query(c.query) THEN 'contains query'
                        WHEN c.query = '<insufficient privilege>' OR
                       regexp_replace(c.query, '^(\s*(/\*([^*]|\*+[^*/])*\*+/|--[^\n]*(\n|$)))+\s*', '')
                         ~* '^\s*(\(*\s*(select|with|values|table|insert|update|delete|merge)\M|prepare\s+(?:"(?:[^"]|"")+"|[[:alnum:]_]+)\s*(?:\(((?:[^()]|\([^()]*\))*)\))?\s+as\s+)'
                        THEN 'compare'
                        ELSE 'omit' END AS kind
              FROM candidates c
        ), limited AS (
            SELECT queryid, calls, query, trusted, roles, kind
              FROM classified
             WHERE kind = 'compare'
             ORDER BY calls DESC NULLS LAST
             LIMIT $1
        )
        SELECT queryid, calls, query, trusted, roles, kind, 0::bigint AS omitted
          FROM limited
        UNION ALL
        SELECT queryid, calls, query, trusted, roles, kind, 0
          FROM classified
         WHERE kind IN ('contains query', 'no text')
        UNION ALL
        SELECT NULL, NULL, NULL, NULL, NULL, 'omit', count(*)
          FROM classified
         WHERE kind = 'omit'
        HAVING count(*) > 0
        ORDER BY omitted, calls DESC NULLS LAST $q$, v_pgss) USING p_max_queries, v_cands
    LOOP
        queryid := r.queryid;
        calls := r.calls;
        query := left(r.query, 300);
        drop_blocker := v_blocker;
        cost_with := NULL; cost_without := NULL; cost_ratio := NULL;
        uses_index_now := NULL; uses_index_after := NULL; plan_changed := NULL;
        shape_with := NULL; shape_without := NULL;
        note := 'candidates from ' || v_source || coalesce('; ' || v_stats_note, '');

        IF r.omitted > 0 THEN
            note := format('omitted %s utility %s', r.omitted,
                           CASE WHEN r.omitted = 1 THEN 'statement' ELSE 'statements' END);
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF r.kind = 'no text' THEN
            note := 'not compared: query text not found';
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF r.kind = 'contains query' THEN
            note := 'not compared: contains a query that may use this index; check it with EXPLAIN';
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF clock_timestamp() - v_start > make_interval(secs => p_timeout_ms / 1000.0) THEN
            note := format('skipped: time budget used up (p_timeout_ms = %s)', p_timeout_ms);
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF v_prehidden THEN
            note := 'skipped: the index is already hidden in this session (hypopg_hide_index),'
                    ' so there is no plan with it to compare; left hidden (hypopg_unhide_index first'
                    ' to check it)';
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF NOT r.trusted THEN
            IF NOT p_trust_other_roles THEN
                note := format('skipped: recorded only by %s, without your privileges; planning would run'
                               ' functions in its text as you (connect as that role to check it, or pass'
                               ' p_trust_other_roles => true)', r.roles);
                RETURN NEXT;
                CONTINUE;
            END IF;
            note := note || format('; planned with your privileges although recorded only by %s'
                                   ' (p_trust_other_roles)', r.roles);
        END IF;

        -- The rewriter resolves type names the way the query did.
        PERFORM pg_catalog.set_config('search_path', v_path, true);
        v_sql := index_deps.explainable_query(r.query);
        PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

        IF v_sql !~* '^\s*(select|with|values|table)\M'
           AND NOT (p_include_dml AND v_sql ~* '^\s*(insert|update|delete|merge)\M') THEN
            note := 'skipped: not a read query (set p_include_dml => true to EXPLAIN DML)';
            RETURN NEXT;
            CONTINUE;
        END IF;

        -- pg_stat_statements stores one statement per entry, so a ";" left
        -- after a trailing one is in a comment or a quoted name; EXECUTE
        -- would run what follows it as a second statement.
        v_sql := regexp_replace(v_sql, ';\s*$', '');
        IF strpos(v_sql, ';') > 0 THEN
            note := 'skipped: the query text contains ";" (in a comment or quoted name)';
            RETURN NEXT;
            CONTINUE;
        END IF;
        v_explain := 'EXPLAIN (GENERIC_PLAN, FORMAT JSON) ' || v_sql;

        BEGIN
            -- search_path changes in this block are undone if it fails.
            PERFORM pg_catalog.set_config('search_path', v_path, true);
            EXECUTE v_explain INTO j_with;
            PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

            -- false: HypoPG did not hide it, so there is nothing to undo.
            EXECUTE v_hide INTO v_ok USING p_index::oid;
            IF v_ok IS NOT TRUE THEN
                RAISE EXCEPTION 'HypoPG did not hide the index';
            END IF;
            v_hidden := true;

            PERFORM pg_catalog.set_config('search_path', v_path, true);
            EXECUTE v_explain INTO j_without;
            PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

            EXECUTE v_unhide USING p_index::oid;
            v_hidden := false;

            cost_with := (j_with -> 0 -> 'Plan' ->> 'Total Cost')::float8;
            cost_without := (j_without -> 0 -> 'Plan' ->> 'Total Cost')::float8;
            cost_ratio := CASE WHEN cost_with > 0
                               THEN round((cost_without / cost_with)::numeric, 2) END;
            uses_index_now := jsonb_path_exists(j_with, 'strict $.** ? (@."Index Name" == $n)',
                                                jsonb_build_object('n', v_index_name));
            uses_index_after := jsonb_path_exists(j_without, 'strict $.** ? (@."Index Name" == $n)',
                                                  jsonb_build_object('n', v_index_name));
            shape_with := index_deps.plan_shape(j_with);
            shape_without := index_deps.plan_shape(j_without);
            plan_changed := shape_with IS DISTINCT FROM shape_without;

            -- The generic plan doesn't use the index, but recorded plans of
            -- this query did, or the index is partial with a constant in its
            -- predicate (can't be proven against $n parameters: "status = $1"
            -- vs "WHERE status = 'open'"). "Unchanged" would understate the
            -- risk, so report unknown.
            IF NOT uses_index_now
               AND (v_source <> 'query text mentions table' OR v_pred_const) THEN
                plan_changed := NULL;
                note := 'unknown: the generic plan does not use the index'
                        || CASE WHEN v_source <> 'query text mentions table'
                                THEN ' but recorded plans of this query did' ELSE '' END
                        || CASE WHEN v_pred_const
                                THEN '; partial index (WHERE ' || v_pred
                                     || ') cannot be matched to $n parameters' ELSE '' END
                        || '; check with EXPLAIN using real values ('
                        || note || ')';
            END IF;

            -- HypoPG hypothetical indexes in this session take part in both
            -- plans, so the result isn't about the real schema.
            IF concat(shape_with, shape_without) ~ 'using <[0-9]+>' THEN
                note := note || '; warning: the plans use a hypothetical HypoPG index from this session'
                             || ' (hypopg_reset() to remove), so this is not the real schema';
            END IF;
        EXCEPTION
            WHEN query_canceled THEN
                -- Cancelled (statement_timeout, pg_cancel_backend): unhide,
                -- or the index stays hidden for the rest of the session.
                IF v_hidden THEN
                    EXECUTE v_unhide USING p_index::oid;
                END IF;
                RAISE;
            WHEN OTHERS THEN
                -- HypoPG state lives in backend memory, not in the
                -- transaction, so it must be undone here explicitly.
                IF v_hidden THEN
                    EXECUTE v_unhide USING p_index::oid;
                    v_hidden := false;
                END IF;
                note := 'skipped: ' || SQLERRM;
        END;

        RETURN NEXT;
    END LOOP;

    IF v_hidden THEN
        EXECUTE v_unhide USING p_index::oid;
    END IF;
    PERFORM pg_catalog.set_config('search_path', v_path, true);
    RETURN;
END;
$$;

COMMENT ON FUNCTION index_deps.index_drop_impact(regclass, boolean, integer, integer, boolean) IS
'Estimate what happens to dependent queries if an index is dropped. Hides the index with HypoPG (this session only), re-plans with EXPLAIN (GENERIC_PLAN), compares cost and plan shape. Never executes queries or drops anything. Works in read-only transactions. An index already hidden in this session (hypopg_hide_index) is left hidden and not compared. Statements that contain a query (cursors, COPY (query), CREATE TABLE AS, CALL, ...) and dependents whose text is not in pg_stat_statements are listed as not compared. Other utility statements are omitted and counted in a summary row. p_timeout_ms is a time budget for the whole call. Queries recorded only by roles without your privileges are skipped unless p_trust_other_roles (planning runs functions in the query text as you).';

GRANT USAGE ON SCHEMA index_deps TO PUBLIC;
GRANT SELECT ON index_deps.plan_index_usage, index_deps.index_dependents,
                index_deps.index_no_dependents TO PUBLIC;

-- The index definition, or NULL when the index is dropped while it is read.
-- pg_get_indexdef finds the index, then its columns; a DROP INDEX or REINDEX
-- CONCURRENTLY committing in between raises "cache lookup failed" (an
-- internal error), which would fail the whole query.
CREATE FUNCTION index_deps.index_def_or_null(p_index oid)
RETURNS text
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    RETURN pg_get_indexdef(p_index);
EXCEPTION WHEN internal_error THEN
    RETURN NULL;
END;
$$;

-- One row per (index, query) from captured plans, with what a developer
-- needs to debug it: the index definition and size, scan types, which other
-- indexes the query's plans used, and the query's statistics from
-- pg_stat_statements (summed over roles and top-level/nested; times in ms).
-- Statistics are NULL when pg_stat_statements no longer has the query.
-- pg_stat_statements is looked up when called, not at install time.
CREATE FUNCTION index_deps.index_query_stats(
    OUT schemaname name,
    OUT tablename name,
    OUT indexname text,
    OUT indexrelid oid,
    OUT indexdef text,
    OUT index_bytes bigint,
    OUT is_unique bool,
    OUT is_partial bool,
    OUT index_role text,
    OUT index_notes text[],
    OUT queryid bigint,
    OUT index_plans bigint,
    OUT index_calls bigint,
    OUT pct_calls_using_index numeric,
    OUT scan_types text,
    OUT ambiguous bool,
    OUT source text,
    OUT other_indexes text[],
    OUT calls bigint,
    OUT total_exec_ms float8,
    OUT mean_exec_ms float8,
    OUT min_exec_ms float8,
    OUT max_exec_ms float8,
    OUT plans bigint,
    OUT total_plan_ms float8,
    OUT mean_plan_ms float8,
    OUT rows bigint,
    OUT rows_per_call numeric,
    OUT shared_blks_hit bigint,
    OUT shared_blks_read bigint,
    OUT cache_hit_pct numeric,
    OUT shared_blks_dirtied bigint,
    OUT shared_blks_written bigint,
    OUT temp_blks_read bigint,
    OUT temp_blks_written bigint,
    OUT io_read_ms float8,
    OUT io_write_ms float8,
    OUT wal_bytes numeric,
    OUT roles name[],
    OUT query text)
RETURNS SETOF record
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_pgss text;
BEGIN
    SELECT format('%I.pg_stat_statements', n.nspname) INTO v_pgss
      FROM pg_extension e
      JOIN pg_namespace n ON n.oid = e.extnamespace
     WHERE e.extname = 'pg_stat_statements';
    IF v_pgss IS NULL THEN
        RAISE EXCEPTION 'index_query_stats needs pg_stat_statements'
            USING HINT = 'CREATE EXTENSION pg_stat_statements; (on RDS/Aurora it is preloaded by default)';
    END IF;

    -- blk_read_time/blk_write_time were renamed shared_blk_*_time in PG 17;
    -- read them through jsonb so the same text works on every version.
    RETURN QUERY EXECUTE format($q$
        WITH d AS (
            SELECT schemaname, tablename, indexname, indexrelid, queryid, plans, calls,
                   scan_types, ambiguous, source, index_role
              FROM index_deps.index_dependents
        ),
        s AS (
            SELECT p.queryid,
                   sum(p.calls)::bigint               AS calls,
                   sum(p.total_exec_time)             AS total_exec_ms,
                   min(p.min_exec_time)               AS min_exec_ms,
                   max(p.max_exec_time)               AS max_exec_ms,
                   sum(p.plans)::bigint               AS plans,
                   sum(p.total_plan_time)             AS total_plan_ms,
                   sum(p.rows)::bigint                AS rows,
                   sum(p.shared_blks_hit)::bigint     AS shared_blks_hit,
                   sum(p.shared_blks_read)::bigint    AS shared_blks_read,
                   sum(p.shared_blks_dirtied)::bigint AS shared_blks_dirtied,
                   sum(p.shared_blks_written)::bigint AS shared_blks_written,
                   sum(p.temp_blks_read)::bigint      AS temp_blks_read,
                   sum(p.temp_blks_written)::bigint   AS temp_blks_written,
                   sum(coalesce(j->>'shared_blk_read_time', j->>'blk_read_time')::float8)   AS io_read_ms,
                   sum(coalesce(j->>'shared_blk_write_time', j->>'blk_write_time')::float8) AS io_write_ms,
                   sum(p.wal_bytes)                   AS wal_bytes,
                   array_agg(DISTINCT r.rolname ORDER BY r.rolname) AS roles,
                   max(p.query)                       AS query
              FROM %s p
              CROSS JOIN LATERAL to_jsonb(p) AS j
              LEFT JOIN pg_roles r ON r.oid = p.userid
             WHERE p.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
               AND p.queryid IN (SELECT d.queryid FROM d)
             GROUP BY p.queryid
        )
        SELECT d.schemaname, d.tablename, d.indexname, d.indexrelid,
               index_deps.index_def_or_null(d.indexrelid),
               pg_relation_size(d.indexrelid),
               x.indisunique,
               x.indpred IS NOT NULL,
               ir.index_role, ir.index_notes,
               d.queryid, d.plans, d.calls,
               round(100.0 * d.calls / nullif(s.calls, 0), 1),
               d.scan_types, d.ambiguous, d.source,
               (SELECT array_agg(DISTINCT o.indexrelid::regclass::text)
                  FROM d o
                 WHERE o.queryid = d.queryid AND o.indexrelid <> d.indexrelid),
               s.calls, s.total_exec_ms, s.total_exec_ms / nullif(s.calls, 0),
               s.min_exec_ms, s.max_exec_ms,
               s.plans, s.total_plan_ms, s.total_plan_ms / nullif(s.plans, 0),
               s.rows, round(s.rows::numeric / nullif(s.calls, 0), 2),
               s.shared_blks_hit, s.shared_blks_read,
               round(100.0 * s.shared_blks_hit / nullif(s.shared_blks_hit + s.shared_blks_read, 0), 1),
               s.shared_blks_dirtied, s.shared_blks_written,
               s.temp_blks_read, s.temp_blks_written,
               s.io_read_ms, s.io_write_ms, s.wal_bytes,
               s.roles, s.query
          FROM d
          JOIN pg_index x ON x.indexrelid = d.indexrelid
          CROSS JOIN LATERAL index_deps.index_role(d.indexrelid) ir
          LEFT JOIN s ON s.queryid = d.queryid
    $q$, v_pgss);
END;
$$;

CREATE VIEW index_deps.index_query_stats AS
    SELECT schemaname, tablename, indexname, indexrelid, indexdef, index_bytes, is_unique,
           is_partial, index_role, index_notes, queryid, index_plans, index_calls,
           pct_calls_using_index, scan_types, ambiguous, source, other_indexes, calls,
           total_exec_ms, mean_exec_ms, min_exec_ms, max_exec_ms, plans, total_plan_ms,
           mean_plan_ms, rows, rows_per_call, shared_blks_hit, shared_blks_read,
           cache_hit_pct, shared_blks_dirtied, shared_blks_written, temp_blks_read,
           temp_blks_written, io_read_ms, io_write_ms, wal_bytes, roles, query
      FROM index_deps.index_query_stats();

GRANT SELECT ON index_deps.index_query_stats TO PUBLIC;
