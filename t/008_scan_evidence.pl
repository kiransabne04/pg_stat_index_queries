use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('scan_evidence');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'pg_stat_index_queries'
compute_query_id = on
});
$node->start;

sub sql
{
	return $node->safe_psql('postgres', $_[0]);
}

sql(q{
	CREATE EXTENSION pg_stat_index_queries;
	CREATE TABLE scan_evidence (a int, b int, c int, d int, e int, f int UNIQUE);
	INSERT INTO scan_evidence SELECT g, g, g, g, g, g FROM generate_series(1, 5000) g;
	CREATE INDEX scan_nested ON scan_evidence (a);
	CREATE INDEX scan_cancelled ON scan_evidence (b);
	CREATE INDEX scan_no_queryid ON scan_evidence (c);
	CREATE INDEX scan_recorded ON scan_evidence (d);
	CREATE INDEX scan_unused ON scan_evidence (e);
	CREATE TABLE scan_partitioned (id int, a int) PARTITION BY RANGE (id);
	CREATE TABLE scan_leaf_1 PARTITION OF scan_partitioned FOR VALUES FROM (1) TO (101);
	CREATE TABLE scan_leaf_2 PARTITION OF scan_partitioned FOR VALUES FROM (101) TO (201);
	CREATE INDEX scan_parent ON scan_partitioned (a);
	INSERT INTO scan_partitioned SELECT g, g % 100 FROM generate_series(1, 200) g;
	ANALYZE scan_evidence, scan_partitioned;
	CREATE FUNCTION scan_inside_function() RETURNS int LANGUAGE plpgsql AS $$
	BEGIN
		RETURN (SELECT d FROM scan_evidence WHERE a = 1);
	END
	$$;
	SELECT pg_stat_index_queries_reset();
});

sql(q{
	SET enable_seqscan = off;
	SELECT scan_inside_function();
	SELECT a FROM scan_evidence WHERE d = 1;
	SET compute_query_id = off;
	SELECT a FROM scan_evidence WHERE c = 1;
	SELECT a FROM scan_evidence WHERE f = 1;
	SELECT id FROM scan_partitioned WHERE a = 5;
	SELECT pg_stat_force_next_flush();
});

my ($rc, undef, $err) = $node->psql('postgres', q{
	SET enable_seqscan = off;
	SET statement_timeout = '500ms';
	SELECT pg_sleep(10) FROM scan_evidence WHERE b = 1;
	RESET statement_timeout;
	SELECT pg_stat_force_next_flush();
}, on_error_stop => 0);
is($rc, 0, 'psql continued after the timeout and flushed statistics');
like($err, qr/canceling statement due to statement timeout/, 'index scan query timed out');

sub verdict
{
	return sql("SELECT verdict FROM pg_index_usage WHERE indexname = '$_[0]'");
}

my $unknown = qr/^unknown: PostgreSQL counted scans/;
for my $idx (qw(scan_nested scan_cancelled scan_no_queryid))
{
	cmp_ok(sql("SELECT idx_scan FROM pg_stat_user_indexes WHERE indexrelname = '$idx'"),
		'>', 0, "PostgreSQL counted a scan of $idx");
	like(verdict($idx), $unknown, "$idx is unknown despite no recorded query");
	is(sql("SELECT count(*) FROM pg_index_no_dependents WHERE indexname = '$idx'"),
		'0', "$idx is excluded from the unused-index view");
}
like(verdict('scan_parent'), $unknown, 'leaf scan evidence covers the partitioned index');
is(sql(q{SELECT idx_scan FROM pg_index_usage WHERE indexname = 'scan_parent'}),
	'2', 'parent exposes both leaf scans');
like(verdict('scan_evidence_f_key'), qr/^unknown: .*unique constraint/, 'unknown verdict still shows the blocker');
like(verdict('scan_unused'), qr/: drop candidate/, 'an unused index remains a drop candidate');
is(verdict('scan_recorded'), 'used by 1 query', 'a recorded scan still identifies the query');
unlike(sql(q{SELECT pg_index_hints('scan_nested')}), qr/write cost without reads/,
	'the hints take the built-in scans into account');

sql(q{SELECT pg_stat_index_queries_reset()});
if ($node->pg_version >= 16)
{
	is(sql(q{SELECT last_idx_scan < tracked_since FROM pg_index_usage WHERE indexname = 'scan_recorded'}),
		't', 'the view exposes the scan time from before the tracker reset');
	like(verdict('scan_recorded'), qr/: drop candidate/, 'scans before the tracking window do not affect the verdict');
}
else
{
	is(sql(q{SELECT last_idx_scan IS NULL FROM pg_index_usage WHERE indexname = 'scan_recorded'}),
		't', 'PostgreSQL 15 has no scan timestamps');
	like(verdict('scan_recorded'), qr/^unknown: .*may predate tracking/, 'PostgreSQL 15 is conservative about older scans');
}

$node->stop;
done_testing();
