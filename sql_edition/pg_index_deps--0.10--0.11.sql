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

CREATE OR REPLACE FUNCTION index_deps.index_drop_impact(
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
