# A logical slot created while a migration is under way must not decode it
#
# Copyright (c) 2022-2026, pgEdge, Inc.
#
# lolor._migration_guard() looks for logical slots before the migration
# writes.  With none, it lets the migration go ahead unprotected.  A slot
# created after that check would decode the migration, and subscribers would
# receive a node-local storage move as row changes, unless the migration
# already has a transaction ID: a new slot waits for every transaction that
# has one and decodes none of them.
#
# The migration is held between the check and its first write by a lock on
# pg_largeobject_metadata, and the slot is created in that gap.
#
# The migration holds an exclusive lock on the database until it commits,
# and a new connection waits for that, so every session used while it runs
# is connected beforehand.
#

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

my $node = PostgreSQL::Test::Cluster->new('migration_slot_race');
$node->init(allows_streaming => 'logical');
$node->append_conf(
	'postgresql.conf', qq{
shared_preload_libraries = 'lolor'
lolor.node = 1
# A transaction ID taken by autovacuum would make the slot wait as well.
autovacuum = off
});
$node->start;

$node->safe_psql(
	'postgres', q{
	CREATE EXTENSION lolor;
	SELECT lo_from_bytea(0, 'moved by the migration');
	CREATE TABLE decoded (id int);
	CREATE PUBLICATION race_pub
	   FOR TABLE lolor.pg_largeobject, lolor.pg_largeobject_metadata, decoded;
});

# Run a query in an open session until it returns 't'.
sub poll_session
{
	my ($session, $sql) = @_;
	for (1 .. $PostgreSQL::Test::Utils::timeout_default * 10)
	{
		return 1 if $session->query_safe($sql) eq 't';
		usleep(100_000);
	}
	return 0;
}

my $locker = $node->background_psql('postgres');
my $migrator = $node->background_psql('postgres');
my $slotter = $node->background_psql('postgres');
my $migrator_pid = $migrator->query_safe("SELECT pg_backend_pid()");
my $slotter_pid = $slotter->query_safe("SELECT pg_backend_pid()");

# EXCLUSIVE rather than ACCESS EXCLUSIVE, which would give this session a
# transaction ID for the slot to wait on.
$locker->query_safe("BEGIN");
$locker->query_safe(
	"LOCK TABLE pg_catalog.pg_largeobject_metadata IN EXCLUSIVE MODE");

$migrator->query_until(
	qr/start/, q(
	SET client_min_messages = warning;
	SET lolor.allow_other_sessions = on;
	\echo start
	SELECT lolor.migrate_to_native();
));

ok( poll_session(
		$locker, qq(
		SELECT count(*) > 0 FROM pg_locks
		 WHERE pid = $migrator_pid AND locktype = 'relation'
		   AND relation = 'pg_catalog.pg_largeobject_metadata'::regclass
		   AND NOT granted)),
	"the migration passed the slot check and waits for its first write");

$slotter->query_until(
	qr/start/, q(
	\echo start
	SELECT 1 FROM pg_create_logical_replication_slot('race_slot', 'pgoutput');
));

# The slot either waits for the migration or, if the migration has no
# transaction ID yet, finishes at once.  psql prints the marker before the
# statement reaches the server, so idle counts only once the statement has
# run.
ok( poll_session(
		$locker, qq(
		SELECT EXISTS (SELECT FROM pg_locks
		                WHERE pid = $slotter_pid AND locktype = 'transactionid'
		                  AND NOT granted)
		    OR EXISTS (SELECT FROM pg_stat_activity
		                WHERE pid = $slotter_pid AND state = 'idle'
		                  AND query LIKE '%pg_create_logical_replication_slot%'))),
	"the slot creation is under way");
is( $locker->query_safe(
		qq(
		SELECT count(*) FROM pg_locks
		 WHERE pid = $slotter_pid AND locktype = 'transactionid'
		   AND NOT granted)),
	'1',
	"the new slot waits for the migration's transaction");

$locker->query_safe("COMMIT");
$migrator->query_safe("SELECT 1");
$slotter->query_safe("SELECT 1");

is( $node->safe_psql(
		'postgres',
		"SELECT count(*) FROM lolor.pg_largeobject_metadata"),
	'0',
	"the migration moved the object out of lolor storage");

# A change after the slot is ready shows that it decodes this database, so
# an empty result for the migration means something.
$node->safe_psql('postgres', "INSERT INTO decoded VALUES (1)");

# pgoutput sends one message per change; the first byte says which kind.
my $changes = $node->safe_psql(
	'postgres', q{
	SELECT string_agg(chr(get_byte(data, 0)), '' ORDER BY lsn)
	  FROM pg_logical_slot_get_binary_changes('race_slot', NULL, NULL,
	         'proto_version', '1', 'publication_names', 'race_pub')
	 WHERE chr(get_byte(data, 0)) IN ('I', 'U', 'D')});
is($changes, 'I',
	"the slot decodes the later insert and nothing from the migration");

$node->safe_psql('postgres', "SELECT pg_drop_replication_slot('race_slot')");

$locker->quit;
$migrator->quit;
$slotter->quit;
$node->stop;

done_testing();
