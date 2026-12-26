# Statements that contain a query (cursors, COPY (query), CREATE TABLE AS, ...)
# may use the index. index_drop_impact can't compare them, so it must name
# each one instead of counting it as an omitted utility statement.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('contains_query');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_stat_statements'
compute_query_id = on
pg_stat_statements.track_utility = on
});
$node->start;
if ($node->pg_version < 16)
{
	$node->stop;
	plan skip_all => 'EXPLAIN GENERIC_PLAN requires PostgreSQL 16 or later';
}

sub sql
{
	return $node->safe_psql('postgres', $_[0]);
}

sql(q{
	CREATE EXTENSION pg_index_deps;
	CREATE EXTENSION pg_stat_statements;
	CREATE EXTENSION hypopg;
	UPDATE index_deps.config SET value = 'none' WHERE key = 'plan_source';
	CREATE TABLE cq (id int, a int);
	INSERT INTO cq SELECT g, g FROM generate_series(1, 1000) g;
	CREATE INDEX cq_a_idx ON cq (a);
	CREATE PROCEDURE "cq proc"() LANGUAGE sql AS 'SELECT count(*) FROM cq WHERE a = 1';
	ANALYZE cq;
	SELECT pg_stat_statements_reset();
});

my %contains = (
	'DECLARE CURSOR' => 'DECLARE c1 NO SCROLL CURSOR WITH HOLD FOR SELECT id FROM cq WHERE a = 1',
	'COPY (query) TO' => q{COPY (SELECT id FROM cq WHERE a = 2) TO '/dev/null'},
	'CREATE TABLE AS' => 'CREATE TABLE made_1 AS SELECT id FROM cq WHERE a = 3',
	'CREATE TEMP TABLE AS, columns and parentheses' =>
	  'CREATE TEMP TABLE IF NOT EXISTS made_2 (x) WITH (fillfactor = 90) AS (SELECT id FROM cq WHERE a = 4)',
	'SELECT INTO' => 'SELECT id INTO made_3 FROM cq WHERE a = 5',
	'WITH ... SELECT INTO' =>
	  'WITH s AS (SELECT id FROM cq WHERE a = 6) SELECT id INTO TEMP made_4 FROM s',
	'CREATE MATERIALIZED VIEW' => 'CREATE MATERIALIZED VIEW "cq mv" AS SELECT id FROM cq WHERE a = 7',
	'REFRESH MATERIALIZED VIEW' => 'REFRESH MATERIALIZED VIEW "cq mv"',
	'EXPLAIN' => 'EXPLAIN SELECT id FROM cq WHERE a = 8',
	'EXPLAIN ANALYZE' => 'EXPLAIN (ANALYZE, COSTS OFF) SELECT id FROM cq WHERE a = 9',
	'CALL' => 'CALL "cq proc"()',
	'DO' => 'DO $$BEGIN PERFORM id FROM cq WHERE a = 10; END$$');
my @order = (
	'DECLARE CURSOR', 'COPY (query) TO', 'CREATE TABLE AS',
	'CREATE TEMP TABLE AS, columns and parentheses', 'SELECT INTO', 'WITH ... SELECT INTO',
	'CREATE MATERIALIZED VIEW', 'REFRESH MATERIALIZED VIEW', 'EXPLAIN', 'EXPLAIN ANALYZE',
	'CALL', 'DO');

# Plain utility statements that name the table: still only counted.
my @omitted = (
	'VACUUM cq',
	'ANALYZE cq',
	q{SET application_name = 'cq'},
	q{COMMENT ON TABLE cq IS 'SELECT a INTO b'},
	'CREATE INDEX cq_id_idx ON cq (id)',
	'ALTER TABLE cq SET (fillfactor = 90)',
	'CREATE TABLE "cq as" (id int, b int GENERATED ALWAYS AS (id + 1) STORED)',
	'CREATE VIEW "cq view" AS SELECT id FROM cq',
	q{COPY cq TO '/dev/null'},
	'BEGIN /* cq */',
	'COMMIT /* cq */');
sql(join(";\n", (map { $contains{$_} } @order), 'SELECT id FROM cq WHERE a = 11',
	'UPDATE cq SET id = id WHERE a = 12', @omitted) . ';');

# How many of the plain statements pg_stat_statements kept (SET and
# transaction commands may be normalized into fewer entries).
my $kept = sql(q{
	SELECT count(DISTINCT queryid) FROM pg_stat_statements
	 WHERE query ~* '\mcq\M'
	   AND query ~* '^(vacuum|analyze|set|comment|create index|alter|create table "cq as"|create view|copy cq|begin|commit)'});
cmp_ok($kept, '>=', 8, 'plain utility statements were recorded');

my $note = 'not compared: contains a query that may use this index; check it with EXPLAIN';
my $rows = sql(qq{
	SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx') WHERE note = '$note'});
is($rows, scalar(@order), 'one row per statement that contains a query');
is(sql(qq{
	SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx')
	 WHERE note = '$note' AND queryid IS NOT NULL AND calls = 1
	   AND cost_with IS NULL AND cost_without IS NULL AND plan_changed IS NULL}),
	scalar(@order), 'those rows carry the queryid and calls, and no estimate');
is(sql(q{SELECT string_agg(note, '|') FROM index_deps.index_drop_impact('cq_a_idx') WHERE queryid IS NULL}),
	"omitted $kept utility statements", 'plain utility statements are still omitted and counted');
is(sql(q{SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx')
	WHERE query LIKE 'SELECT id FROM cq WHERE a = %' AND uses_index_now}),
	'1', 'the plain read is still compared');
is(sql(qq{
	SELECT count(*) FILTER (WHERE note = '$note'),
	       count(*) FILTER (WHERE note <> '$note' AND queryid IS NOT NULL)
	  FROM index_deps.index_drop_impact('cq_a_idx', p_max_queries => 1)}),
	scalar(@order) . '|1', 'p_max_queries limits only the statements that can be compared');
is(sql(qq{
	SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx', p_timeout_ms => 0) WHERE note = '$note'}),
	scalar(@order), 'a used-up time budget does not hide them');
is(sql(q{SELECT count(*) FROM hypopg_hidden_indexes()}), '0', 'nothing stays hidden');

# The classifier alone: spellings that are easy to get wrong.
my @cases = (map({ [ $contains{$_}, 't', $_ ] } @order), map({ [ $_, 'f', $_ ] } @omitted),
	[ '/* app */ -- x' . "\n" . 'copy ( select 1 ) to stdout', 't', 'leading comments' ],
	[ 'CREATE /* x */ UNLOGGED TABLE t AS EXECUTE p', 't', 'comment between keywords' ],
	[ 'CREATE TABLE "a ""as"" b" AS TABLE c', 't', 'quoted name' ],
	[ 'CREATE TABLE "as" (id int)', 'f', 'quoted "as" is a name' ],
	[ 'CREATE TABLE s.as (id int)', 'f', 'qualified name after a dot' ],
	[ q{CREATE TABLE t (a text DEFAULT ' as select ')}, 'f', 'string literal' ],
	[ 'CREATE TABLE p1 PARTITION OF p FOR VALUES FROM (1) TO (2)', 'f', 'partition' ],
	[ 'SELECT a AS "into" FROM t', 'f', 'quoted into' ],
	[ 'SELECT a AS into FROM t', 'f', 'into as a label' ],
	[ q{SELECT ' into ' || E'it\\'s into' FROM t}, 'f', 'into in strings' ],
	[ 'SELECT a FROM t /* into */', 'f', 'into in a comment' ],
	[ 'WITH i AS (INSERT INTO t VALUES ($1) RETURNING a) SELECT a FROM i', 'f', 'INSERT in a CTE' ],
	[ 'WITH s AS (SELECT $1) INSERT INTO t SELECT a FROM s', 'f', 'WITH ... INSERT' ],
	[ 'WITH s AS (SELECT $1) MERGE INTO t USING s ON true WHEN MATCHED THEN DELETE', 'f', 'WITH ... MERGE' ],
	[ 'INSERT INTO t SELECT a FROM u', 'f', 'INSERT ... SELECT is shown as data-changing' ],
	[ 'PREPARE p AS SELECT a FROM t', 'f', 'PREPARE is compared' ],
	[ 'COPY t (a, b) FROM STDIN', 'f', 'COPY with a column list' ],
	[ 'CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$SELECT a INTO b$$', 'f', 'CREATE FUNCTION' ],
	[ '<insufficient privilege>', 'f', 'hidden text' ]);
for my $c (@cases)
{
	my ($q, $want, $name) = @$c;
	is(sql("SELECT index_deps.contains_query(\$cq_text\$$q\$cq_text\$)"), $want, "contains_query: $name");
}

# With pg_stat_statements.track = all, the function's own EXPLAINs are
# recorded. They are not the user's queries.
sql(q{
	SELECT pg_stat_statements_reset();
	SELECT id FROM cq WHERE a = 13;
	SET pg_stat_statements.track = 'all';
	SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx');
});
is(sql(qq{SELECT count(*) FROM index_deps.index_drop_impact('cq_a_idx') WHERE note = '$note'}),
	'0', q{the function's own EXPLAIN statements are not reported});

$node->stop;
done_testing();
