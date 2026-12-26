# A dependent query whose text is not in pg_stat_statements (a cursor's inner
# query, an evicted or reset entry) can't be compared. It must be listed all
# the same: no rows at all would read as "nothing depends on this index".
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('missing_text');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_stat_plans,pg_stat_statements'
compute_query_id = on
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
	CREATE TABLE mt (id int, a int);
	INSERT INTO mt SELECT g, g FROM generate_series(1, 5000) g;
	CREATE INDEX mt_a_idx ON mt (a);
	CREATE INDEX mt_unused_idx ON mt (id);
	ANALYZE mt;
});

my $note = 'not compared: query text not found';
# The order in docs/INSTALL.md. pg_stat_plans 2.1 loaded after
# pg_stat_statements keeps utility statements out of pg_stat_statements.
cmp_ok(sql(q{SELECT count(*) FROM pg_stat_statements WHERE query LIKE 'CREATE INDEX mt%'}),
	'==', 2, 'utility statements are recorded with this library order');

my $impact = qq{
	SELECT count(*), count(queryid), count(*) FILTER (WHERE note = '$note'),
	       count(cost_with), count(query)
	  FROM index_deps.index_drop_impact('mt_a_idx')};

# Captured plans: the plan outlives the pg_stat_statements entry.
sql(q{
	SELECT id FROM mt WHERE a = 1;
	SELECT count(*) FROM mt WHERE a = 2;
	SELECT pg_stat_force_next_flush();
});
is(sql(q{SELECT count(DISTINCT queryid) FROM index_deps.index_dependents WHERE indexname = 'mt_a_idx'}),
	'2', 'captured plans: two dependents');
is(sql($impact), '2|2|0|2|2', 'captured plans: both are compared while their text is known');
sql('SELECT pg_stat_statements_reset()');
is(sql($impact), '2|2|2|0|0', 'captured plans: both are listed after their text is gone');
is(sql(qq{
	SELECT count(*) FROM index_deps.index_drop_impact('mt_a_idx', p_max_queries => 1, p_timeout_ms => 0)
	 WHERE note = '$note'}), '2', 'neither p_max_queries nor the time budget hides them');
is(sql(qq{
	SELECT count(*) FROM index_deps.index_drop_impact('mt_a_idx') i
	  JOIN index_deps.index_dependents d ON d.queryid = i.queryid AND d.calls = i.calls
	 WHERE d.indexname = 'mt_a_idx' AND i.note = '$note'}), '2', 'with the queryid and calls of the dependents view');
sql(q{SELECT id FROM mt WHERE a = 3; SELECT pg_stat_force_next_flush();});
is(sql($impact), '2|2|1|1|1', 'a query with known text is compared next to one without');
is(sql(q{SELECT count(*) FROM hypopg_hidden_indexes()}), '0', 'nothing stays hidden');

# The native extension as the source. A cursor's query is recorded under its
# own queryid; pg_stat_statements has only the DECLARE statement.
SKIP:
{
	skip 'the native extension is not installed', 6
	  if sql(q{SELECT count(*) FROM pg_available_extensions WHERE name = 'pg_stat_index_queries'}) eq '0';
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_stat_plans,pg_stat_statements,pg_stat_index_queries'");
	$node->restart;
	sql(q{
		CREATE EXTENSION pg_stat_index_queries;
		SELECT pg_stat_statements_reset();
		SELECT pg_stat_index_queries_reset();
		BEGIN;
		DECLARE c CURSOR FOR SELECT id FROM mt WHERE a = 4;
		FETCH ALL FROM c;
		CLOSE c;
		COMMIT;
	});
	is(sql(q{SELECT count(*) FROM pg_index_dependents WHERE indexname = 'mt_a_idx'}),
		'1', 'native: the cursor is a dependent');
	is(sql($impact), '1|1|1|0|0', 'native: the cursor is listed although its text is not found');
	is(sql(q{SELECT count(*) FROM index_deps.index_drop_impact('mt_a_idx') i
		JOIN pg_index_dependents d ON d.queryid = i.queryid WHERE d.indexname = 'mt_a_idx'}),
		'1', 'native: with the queryid of pg_index_dependents');
	sql('SELECT id FROM mt WHERE a = 5');
	is(sql($impact), '1|1|0|1|1',
		'native: compared once the same query has also run on its own');
	sql(q{SELECT count(*) FROM mt WHERE a = 6; SELECT max(id) FROM mt WHERE a = 7;
		SELECT pg_stat_statements_reset();});
	is(sql($impact), '3|3|3|0|0', 'native: all dependents are listed after a pg_stat_statements reset');
	is(sql(q{SELECT count(*) FROM index_deps.index_drop_impact('mt_unused_idx')}),
		'0', 'native: an index without dependents still gives no rows');
}

$node->stop;
done_testing();
