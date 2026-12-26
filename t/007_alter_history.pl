use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('alter_history');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_stat_index_queries'
compute_query_id = on
pg_stat_index_queries.max = 100
max_prepared_transactions = 2
});
$node->start;

sub sql
{
	return $node->safe_psql('postgres', $_[0]);
}

sql(q{
	CREATE EXTENSION pg_stat_index_queries;
	CREATE TABLE alter_history (id int, a int);
	INSERT INTO alter_history SELECT g, g FROM generate_series(1, 50000) g;
	CREATE INDEX alter_history_a ON alter_history (a);
	ANALYZE alter_history;
	SELECT id FROM alter_history WHERE a = 5;
});

sub history
{
	return sql(q{SELECT count(*) FROM pg_index_dependents WHERE indexname = 'alter_history_a'});
}

is(history(), '1', 'index scan is recorded before ALTER TABLE');
my $old_oid = sql(q{SELECT 'alter_history_a'::regclass::oid});
sql(q{BEGIN; ALTER TABLE alter_history ALTER COLUMN a TYPE bigint; ROLLBACK;});
is(sql(q{SELECT 'alter_history_a'::regclass::oid}), $old_oid, 'rollback restores the original index OID');
is(history(), '1', 'rollback preserves the original index history');
like(sql(q{SELECT verdict FROM pg_index_usage WHERE indexname = 'alter_history_a'}),
	qr/^used by 1 quer/, 'the restored index is still reported as used');

sql(q{
	BEGIN;
	SAVEPOINT before_alter;
	ALTER TABLE alter_history ALTER COLUMN a TYPE bigint;
	ROLLBACK TO before_alter;
	COMMIT;
});
is(history(), '1', 'savepoint rollback followed by commit preserves history');

sql(q{BEGIN; ALTER TABLE alter_history ALTER COLUMN a TYPE bigint; COMMIT;});
isnt(sql(q{SELECT 'alter_history_a'::regclass::oid}), $old_oid, 'committed ALTER rebuilds the index');
is(history(), '1', 'committed ALTER moves history to the replacement index');
is(sql("SELECT count(*) FROM pg_stat_index_queries WHERE indexrelid = $old_oid"),
	'0', 'committed ALTER frees entries under the old OID');

sql(q{
	BEGIN;
	SAVEPOINT first_alter;
	ALTER TABLE alter_history ALTER COLUMN a TYPE int;
	RELEASE SAVEPOINT first_alter;
	ALTER TABLE alter_history ALTER COLUMN a TYPE bigint;
	COMMIT;
});
is(history(), '1', 'two ALTERs in one transaction carry history to the final index');

sql(q{REINDEX INDEX CONCURRENTLY alter_history_a;});
is(history(), '1', 'REINDEX CONCURRENTLY still moves the history');

sql(q{
	CREATE TABLE alter_partitioned (id int, a int) PARTITION BY RANGE (id);
	CREATE TABLE alter_leaf PARTITION OF alter_partitioned FOR VALUES FROM (1) TO (100);
	CREATE INDEX alter_partitioned_a ON alter_partitioned (a);
	INSERT INTO alter_partitioned SELECT g, g FROM generate_series(1, 99) g;
	SET enable_seqscan = off;
	SELECT id FROM alter_partitioned WHERE a = 5;
	BEGIN;
	ALTER TABLE alter_partitioned ALTER COLUMN a TYPE bigint;
	ROLLBACK;
});
my $partition_usage = q{SELECT queries FROM pg_index_usage WHERE indexname = 'alter_partitioned_a'};
is(sql($partition_usage), '1', 'partition index history rolls up after rollback');
sql(q{ALTER TABLE alter_partitioned ALTER COLUMN a TYPE bigint;});
is(sql($partition_usage), '1', 'partition index history rolls up after commit');

sql(q{
	SELECT pg_stat_index_queries_reset();
	SET enable_seqscan = off;
	SELECT 'SELECT id' || repeat(' + 1', g) || ' FROM alter_history WHERE a = 5;'
	  FROM generate_series(1, 99) g \gexec
});
is(sql(q{SELECT entries || ',' || dealloc FROM pg_stat_index_queries_info}),
	'99,0', 'one free entry remains before ALTER');
sql(q{ALTER TABLE alter_history ALTER COLUMN a TYPE int;});
is(history(), '99', 'ALTER carries all history when the hash is nearly full');
sql(q{SET enable_seqscan = off; SELECT id FROM alter_history WHERE a = 5;});
is(sql(q{SELECT entries || ',' || dealloc FROM pg_stat_index_queries_info}),
	'100,0', 'ALTER leaves room for a new query without evicting entries');

# Two-phase commit: COMMIT PREPARED can run in another backend, which doesn't
# know the old and new OIDs. The history stays under the old OID, and the
# tracker says that its data is incomplete until the next reset.
sql(q{
	SELECT pg_stat_index_queries_reset();
	SET enable_seqscan = off;
	SELECT id FROM alter_history WHERE a = 5;
});
is(sql('SELECT pg_stat_index_queries_sampled()'), 'f', 'tracking is complete before PREPARE TRANSACTION');
sql(q{
	BEGIN;
	ALTER TABLE alter_history ALTER COLUMN a TYPE bigint;
	PREPARE TRANSACTION 'rolled_back';
});
is(sql('SELECT pg_stat_index_queries_sampled()'), 't', 'PREPARE TRANSACTION flags incomplete tracking');
sql(q{ROLLBACK PREPARED 'rolled_back'});
is(history(), '1', 'ROLLBACK PREPARED keeps the history');
sql(q{
	BEGIN;
	ALTER TABLE alter_history ALTER COLUMN a TYPE bigint;
	PREPARE TRANSACTION 'committed';
});
sql(q{COMMIT PREPARED 'committed'});
is(history(), '0', 'COMMIT PREPARED does not move the history');
is(sql('SELECT pg_stat_index_queries_sampled()'), 't', 'tracking stays flagged after COMMIT PREPARED');
my $verdict = q{SELECT verdict FROM pg_index_usage WHERE indexname = 'alter_history_a'};
like(sql($verdict), qr/^unknown: some statements or index history were not recorded since /,
	'the verdict is true when the cause is two-phase commit');
unlike(sql($verdict), qr/sampl/, 'the verdict does not blame sampling');
sql(q{SET enable_seqscan = off; SELECT id FROM alter_history WHERE a = 5;});
is(sql($verdict), 'used by 1 query (counts may be incomplete or estimated)',
	'nor does the note on the counts of a used index');
sql('SELECT pg_stat_index_queries_reset()');
is(sql('SELECT pg_stat_index_queries_sampled()'), 'f', 'a reset clears the flag');

$node->stop;
done_testing();
