# With recorded dependents (the native extension or captured plans),
# COPY (query), CREATE TABLE AS and the like are not among them: their query
# is nested or has no captured plan. index_drop_impact must still name the
# ones that mention the index's table, next to the recorded dependents.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('mixed_sources');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_stat_plans,pg_stat_statements'
compute_query_id = on
pg_stat_statements.track = top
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
	CREATE EXTENSION pg_stat_statements;
	CREATE EXTENSION pg_stat_plans;
	CREATE EXTENSION hypopg;
	CREATE EXTENSION pg_index_deps;
	CREATE TABLE mx (id int, a int);
	INSERT INTO mx SELECT g, g FROM generate_series(1, 5000) g;
	CREATE INDEX mx_a_idx ON mx (a);
	CREATE TABLE mx_other (id int, a int);
	ANALYZE mx;
});

my $note = 'not compared: contains a query that may use this index; check it with EXPLAIN';
my $listed = qq{
	SELECT string_agg(split_part(query, ' ', 1), ',' ORDER BY query COLLATE "C")
	  FROM index_deps.index_drop_impact('mx_a_idx') WHERE note = '$note'};
my $workload = q{
	SELECT id FROM mx WHERE a = 1;
	COPY (SELECT id FROM mx WHERE a = 2) TO '/dev/null';
	DROP TABLE IF EXISTS mx_made;
	CREATE TABLE mx_made AS SELECT id FROM mx WHERE a = 3;
	COPY (SELECT id FROM mx_other) TO '/dev/null';
	COPY mx TO '/dev/null';
	COMMENT ON TABLE mx IS 'plain utility statement';
	SELECT pg_stat_force_next_flush();
};

sub check_source
{
	my ($source, $dependents) = @_;

	sql($workload);
	is(sql($dependents), '1', "$source: only the plain SELECT is a recorded dependent");
	is(sql($listed), 'COPY,CREATE', "$source: COPY (query) and CREATE TABLE AS are listed");
	is(sql(q{SELECT count(*) FROM index_deps.index_drop_impact('mx_a_idx')
		WHERE uses_index_now AND note LIKE 'candidates from %'}),
		'1', "$source: the plain SELECT is still compared");
	is(sql(q{SELECT count(*) || ',' || count(DISTINCT queryid)
		FROM index_deps.index_drop_impact('mx_a_idx')}),
		'3,3', "$source: nothing else is added and no queryid is repeated");
	is(sql(qq{SELECT count(*) FROM index_deps.index_drop_impact('mx_a_idx', p_max_queries => 1)
		WHERE note = '$note'}), '2', "$source: p_max_queries does not hide them");
	# The function's own EXPLAINs mention the table as well.
	sql(q{SET pg_stat_statements.track = 'all';
		SELECT count(*) FROM index_deps.index_drop_impact('mx_a_idx');});
	is(sql($listed), 'COPY,CREATE', "$source: the function's own EXPLAINs are not listed");
}

my $captured = q{SELECT count(DISTINCT queryid) FROM index_deps.index_dependents WHERE indexname = 'mx_a_idx'};
sql('SELECT pg_stat_statements_reset()');
check_source('captured plans', $captured);
my $cursor = q{
	BEGIN;
	DECLARE c CURSOR FOR SELECT id FROM mx WHERE a = 4;
	FETCH ALL FROM c;
	CLOSE c;
	COMMIT;
};
sql($cursor);
is(sql($listed), 'COPY,CREATE,DECLARE', 'captured plans: a cursor is listed, its plan was not captured');

SKIP:
{
	skip 'the native extension is not installed', 8
	  if sql(q{SELECT count(*) FROM pg_available_extensions WHERE name = 'pg_stat_index_queries'}) eq '0';
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_stat_plans,pg_stat_statements,pg_stat_index_queries'");
	$node->restart;
	sql(q{
		CREATE EXTENSION pg_stat_index_queries;
		SELECT pg_stat_statements_reset();
		SELECT pg_stat_index_queries_reset();
	});
	check_source('native', q{SELECT count(*) FROM pg_index_dependents WHERE indexname = 'mx_a_idx'});

	# The native extension records a cursor's query under the queryid of the
	# plain query, so the DECLARE statement would repeat a listed dependent.
	sql($cursor);
	is(sql(q{SELECT calls_executed FROM pg_index_dependents WHERE indexname = 'mx_a_idx'}),
		'2', 'native: the cursor counts as a call of the plain query');
	is(sql($listed), 'COPY,CREATE', 'native: DECLARE does not repeat the recorded query');
}

$node->stop;
done_testing();
