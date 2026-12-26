use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('drop_impact_utility');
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
	CREATE TABLE impact_noise (id int, a int);
	CREATE INDEX noise_idx ON impact_noise (a);
	INSERT INTO impact_noise VALUES (1, 1), (2, 2);
	UPDATE impact_noise SET id = 3 WHERE a = 1;
	DELETE FROM impact_noise WHERE a = 2;
	ANALYZE impact_noise;
	COMMENT ON TABLE impact_noise IS 'Drop-impact fixture';
	SELECT id FROM impact_noise WHERE a = 1;
	SELECT pg_stat_force_next_flush();
});

my @counts = split /\|/, sql(q{
	SELECT count(*) FILTER (WHERE query ~* '^(create|analyze|comment)\M'),
	       count(*) FILTER (WHERE queryid IS NULL AND note = 'omitted 4 utility statements'),
	       count(*) FILTER (WHERE query ~* '^(insert|update|delete)\M'
	                         AND note LIKE 'skipped: not a read query%'),
	       count(*) FILTER (WHERE query LIKE 'SELECT id FROM%' AND cost_with IS NOT NULL)
	  FROM index_deps.index_drop_impact('noise_idx');
});
is($counts[0], '0', 'utility statements are omitted');
is($counts[1], '1', 'one summary counts all four omitted statements');
is($counts[2], '3', 'INSERT, UPDATE and DELETE are still shown as skipped');
is($counts[3], '1', 'the read query is still compared');

is(sql(q{
	SELECT count(*) FILTER (WHERE note = 'omitted 4 utility statements'),
	       count(*) FILTER (WHERE queryid IS NOT NULL),
	       count(*) FILTER (WHERE query ~* '^(select|insert|update|delete)\M')
	  FROM index_deps.index_drop_impact('noise_idx', p_max_queries => 1);
}), '1|1|1', 'the cap applies to relevant statements and the summary still counts every omission');

$node->stop;
done_testing();
