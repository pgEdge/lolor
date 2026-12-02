# lolor.allow_other_sessions, the stale-call check and the switch lock
#
# Copyright (c) 2022-2026, pgEdge, Inc.
#
# An HA manager such as Patroni keeps client connections open that never use
# large objects, so the sole-session check could never pass where lolor lives
# in the same database.  lolor.allow_other_sessions skips the count.  What
# keeps that safe is that a session which did use large objects before the
# switch gets an error on its next call instead of reaching the store that is
# no longer in use, and that the switch waits for transactions that are
# using large objects.
#

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('other_sessions');
$node->init;
$node->append_conf(
	'postgresql.conf', qq{
shared_preload_libraries = 'lolor'
lolor.node = 1
max_prepared_transactions = 2
});
$node->start;

$node->safe_psql('postgres', "CREATE EXTENSION lolor");
$node->safe_psql('postgres', "SELECT lolor.disable()");

# Run a query in a background session and return its stderr.  query() leaves
# stderr in place, and query_safe() dies on anything there, so clear it.
sub query_stderr
{
	my ($session, $sql) = @_;
	$session->{stderr} = '';
	$session->query($sql);
	my $err = $session->{stderr};
	$session->{stderr} = '';
	return $err;
}

# ##############################################################################
# A connection that never uses large objects

my $manager = $node->background_psql('postgres',
	extra_params => [ '-v', 'ON_ERROR_STOP=0' ]);
$manager->query_safe("SET application_name = 'Patroni heartbeat'");

my ($result, $stdout, $stderr) =
  $node->psql('postgres', "SELECT lolor.enable()");
isnt($result, 0, "enable() still refuses by default");
like(
	$stderr,
	qr/while other sessions are connected.*\n.*\n.*lolor\.allow_other_sessions/,
	"the refusal points at lolor.allow_other_sessions");

($result, $stdout, $stderr) = $node->psql('postgres',
	"SET lolor.allow_other_sessions = on; SELECT lolor.enable()");
is($result, 0, "enable() runs with the setting on");
is($stdout, 't', "and enables lolor");

($result, $stdout, $stderr) = $node->psql('postgres',
	"SET lolor.allow_other_sessions = on; SELECT lolor.disable()");
is($stdout, 't', "disable() runs with the setting on");

$node->safe_psql('postgres', "CREATE ROLE lolor_plain LOGIN");
($result, $stdout, $stderr) = $node->psql(
	'postgres',
	"SET lolor.allow_other_sessions = on",
	extra_params => [ '-U', 'lolor_plain' ]);
like(
	$stderr,
	qr/permission denied to set parameter "lolor\.allow_other_sessions"/,
	"only a superuser can set it");

# ##############################################################################
# A session that used native large objects before lolor was enabled

my $native = $node->safe_psql('postgres',
	"SELECT lo_from_bytea(0, 'native object')");

my $user = $node->background_psql('postgres',
	extra_params => [ '-v', 'ON_ERROR_STOP=0' ]);
# A prepared statement keeps the OID of a built-in function it resolved: the
# plan cache does not track built-in functions, so the rename does not
# invalidate it.
$user->query_safe("PREPARE get_lo(oid) AS SELECT lo_get(\$1)");
ok($user->query_safe("EXECUTE get_lo($native)") ne '',
	"the prepared lo_get() works while lolor is disabled");

$node->safe_psql('postgres',
	"SET lolor.allow_other_sessions = on; SELECT lolor.enable()");

my $err = query_stderr($user, "EXECUTE get_lo($native)");
like(
	$err,
	qr/function lo_get_orig is no longer the large object implementation in use/,
	"after enable() the cached native lo_get() is refused");
like(
	$err,
	qr/lolor was enabled after this statement or session looked up the large object functions/,
	"the detail says what happened");

# A new statement resolves the name again and reaches lolor.
my $created = $user->query_safe("SELECT lo_from_bytea(0, 'lolor object')");
is( $node->safe_psql(
		'postgres',
		"SELECT count(*) FROM lolor.pg_largeobject_metadata WHERE oid = $created"
	),
	'1',
	"a freshly resolved lo_from_bytea() writes to lolor storage");

# ##############################################################################
# The other direction: a session that used lolor before it was disabled

# lolor's functions are not built in, so a cached plan that calls them is
# invalidated by the rename and looks the name up again.  libpq's fastpath
# OIDs are not: it looks them up once per connection, on the first client
# large object call, and psql's \lo_import uses them.

my $file = PostgreSQL::Test::Utils::tempdir() . '/lo_import.txt';
PostgreSQL::Test::Utils::append_to_file($file, 'imported through fastpath');

my $importer = $node->background_psql('postgres',
	extra_params => [ '-v', 'ON_ERROR_STOP=0' ]);
# background_psql runs psql quietly, so \lo_import prints nothing; LASTOID
# holds the new object.
like($importer->query_safe("\\lo_import '$file'\n\\echo :LASTOID"),
	qr/^[1-9]\d*$/, "\\lo_import works while lolor is enabled");

$node->safe_psql('postgres',
	"SET lolor.allow_other_sessions = on; SELECT lolor.disable()");

like(
	query_stderr($importer, "\\lo_import '$file'"),
	qr/function lolor_lo_\w+ is no longer the large object implementation in use/,
	"after disable() the cached lolor function is refused");
$importer->quit;

# ##############################################################################
# The switch waits for a transaction that is using large objects.  It takes
# the switch lock before the database lock, so new connections, such as the
# ones this test makes to look, are not held up meanwhile.

$user->query_safe("BEGIN");
$user->query_safe("SELECT lo_get($native)");

my $switcher = $node->background_psql('postgres');
$switcher->query_until(
	qr/start/, q(
	SET client_min_messages = warning;
	SET lolor.allow_other_sessions = on;
	\echo start
	SELECT lolor.enable();
));

$node->poll_query_until(
	'postgres', qq(
	SELECT count(*) = 1 FROM pg_locks
	 WHERE locktype = 'object'
	   AND classid = 'pg_proc'::regclass
	   AND objid = 'pg_catalog.lo_open(oid,int4)'::regprocedure
	   AND mode = 'AccessExclusiveLock'
	   AND NOT granted)
) or die "enable() did not wait for the large object transaction";

is( $node->safe_psql(
		'postgres', "SELECT lolor.is_enabled()"),
	'f',
	"lolor is still disabled while the transaction is open");

$user->query_safe("COMMIT");
$switcher->query_safe("SELECT 1");
is($node->safe_psql('postgres', "SELECT lolor.is_enabled()"),
	't', "enable() finished once the transaction ended");

$switcher->quit;

# ##############################################################################
# Without the setting there is nothing to wait for: the count would refuse
# anyway, so a transaction that is using large objects is refused at once.

$user->query_safe("BEGIN");
$user->query_safe("SELECT lo_from_bytea(0, 'in an open transaction')");
($result, $stdout, $stderr) =
  $node->psql('postgres', "SELECT lolor.disable()");
isnt($result, 0, "disable() refuses without waiting when the setting is off");
like(
	$stderr,
	qr/cannot disable lolor while other sessions are using large objects/,
	"the refusal says why");
$user->query_safe("ROLLBACK");

# A prepared transaction that used large objects holds the lock until it is
# finished, which may be never.  Refuse and name it instead of waiting.

$user->query_safe("BEGIN");
$user->query_safe("SELECT lo_from_bytea(0, 'in a prepared transaction')");
$user->query_safe("PREPARE TRANSACTION 'lolor_prepared'");
($result, $stdout, $stderr) = $node->psql('postgres',
	"SET lolor.allow_other_sessions = on; SELECT lolor.disable()");
isnt($result, 0, "disable() refuses while a prepared transaction holds the lock");
like(
	$stderr,
	qr/while a prepared transaction that used large objects is pending/,
	"the refusal names the prepared transaction");
$node->safe_psql('postgres', "ROLLBACK PREPARED 'lolor_prepared'");

# A large object call inside an EXCEPTION block that rolls back keeps the
# switch lock until the whole transaction ends.  PL/pgSQL reuses the
# expression for the rest of the transaction without checking it again, so
# a switch must not commit in between.

$user->query_safe("BEGIN");
$user->query_safe(
	q{DO $$
BEGIN
  BEGIN
    PERFORM lo_from_bytea(0, 'in a rolled back block');
    RAISE EXCEPTION 'roll back the block';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;
END $$});
my $user_pid = $user->query_safe("SELECT pg_backend_pid()");
is( $node->safe_psql(
		'postgres', qq(
		SELECT count(*) FROM pg_locks
		 WHERE locktype = 'object'
		   AND classid = 'pg_proc'::regclass
		   AND objid = 'pg_catalog.lo_open_orig(oid,int4)'::regprocedure
		   AND mode = 'AccessShareLock' AND granted
		   AND pid = $user_pid)),
	'1',
	"the switch lock outlives the rolled back block");
$user->query_safe("ROLLBACK");

$user->quit;
$manager->quit;
$node->stop;

done_testing();
