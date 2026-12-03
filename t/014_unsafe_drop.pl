# lolor.allow_unsafe_drop with another session connected, and with the
# library and the installed extension at different versions
#
# Copyright (c) 2022-2026, pgEdge, Inc.
#
# The unsafe drop skips the sole-session and version checks but still puts
# the native large object function names back.  A session that was already
# connected keeps the OIDs of lolor's functions, which the drop removes, so
# it has to reconnect; the drop says so.
#

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('unsafe_drop');
$node->init;
$node->append_conf(
	'postgresql.conf', qq{
shared_preload_libraries = 'lolor'
lolor.node = 1
});
$node->start;

# quit waits for psql to exit, not for its backend, and the session checks
# would still count a backend that has not exited yet.
sub wait_for_other_sessions_to_exit
{
	$node->poll_query_until(
		'postgres', qq(
		SELECT count(*) = 0 FROM pg_stat_activity
		 WHERE datname = current_database()
		   AND backend_type = 'client backend'
		   AND pid <> pg_backend_pid()))
	  or die "the other sessions' backends did not exit";
	return;
}

# Every native function lolor parks is back under its own name, and nothing
# parked or moved aside is left in pg_catalog.
sub check_names_restored
{
	my ($what) = @_;

	is( $node->safe_psql(
			'postgres', q{
			SELECT count(*) FROM pg_proc
			 WHERE pronamespace = 'pg_catalog'::regnamespace
			   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%')}),
		'0',
		"$what: nothing is left parked or moved aside");
	is( $node->safe_psql(
			'postgres', q{
			SELECT count(*) FROM pg_proc
			 WHERE pronamespace = 'pg_catalog'::regnamespace
			   AND oid < 16384
			   AND proname IN ('lo_open', 'lo_close', 'lo_creat', 'lo_create',
			                   'loread', 'lowrite', 'lo_export',
			                   'lo_from_bytea', 'lo_get', 'lo_import',
			                   'lo_lseek', 'lo_lseek64', 'lo_put', 'lo_tell',
			                   'lo_tell64', 'lo_truncate', 'lo_truncate64',
			                   'lo_unlink')}),
		'20',
		"$what: all 20 native functions have their names back");
	return;
}

my ($result, $stdout, $stderr);

my $file = PostgreSQL::Test::Utils::tempdir() . '/lo_import.txt';
PostgreSQL::Test::Utils::append_to_file($file, 'imported through fastpath');

# ##############################################################################
# Another session that has used large objects stays connected

$node->safe_psql('postgres', "CREATE EXTENSION lolor");

# libpq looks up the large object function OIDs once per connection, on the
# first client large object call, and psql's \lo_import uses them.
# background_psql runs psql quietly, so \lo_import prints nothing; LASTOID
# holds the new object.
my $user = $node->background_psql('postgres',
	extra_params => [ '-v', 'ON_ERROR_STOP=0' ]);
my $stored = $user->query_safe("\\lo_import '$file'\n\\echo :LASTOID");
like($stored, qr/^[1-9]\d*$/, "\\lo_import works while lolor is enabled");
is( $node->safe_psql(
		'postgres',
		"SELECT count(*) FROM lolor.pg_largeobject_metadata WHERE oid = $stored"
	),
	'1',
	"and stores the object in lolor storage");

# Without the setting the drop is refused for the stored object.
($result, $stdout, $stderr) =
  $node->psql('postgres', "DROP EXTENSION lolor");
isnt($result, 0, "without the setting the drop is refused");
like($stderr, qr/cannot drop lolor storage while it holds 1 large object/,
	"for the object still in lolor storage");

($result, $stdout, $stderr) = $node->psql('postgres',
	"SET lolor.allow_unsafe_drop = on; DROP EXTENSION lolor");
is($result, 0, "with lolor.allow_unsafe_drop the drop goes through");
like(
	$stderr,
	qr/reconnect existing client sessions; they cache large object function OIDs/,
	"and tells the other sessions to reconnect");
is($node->safe_psql('postgres',
		"SELECT count(*) FROM pg_extension WHERE extname = 'lolor'"),
	'0', "the extension is gone");
check_names_restored("drop with another session connected");

# The other session still has the OIDs of lolor's functions, which are gone.
$user->{stderr} = '';
$user->query("\\lo_import '$file'");
like($user->{stderr}, qr/function with OID \d+ does not exist/,
	"the session that was connected fails until it reconnects");
$user->{stderr} = '';
$user->quit;

# Once it reconnects it reaches the native functions.
$user = $node->background_psql('postgres');
my $native = $user->query_safe("\\lo_import '$file'\n\\echo :LASTOID");
like($native, qr/^[1-9]\d*$/, "after reconnecting \\lo_import works");
is( $node->safe_psql(
		'postgres',
		"SELECT convert_from(lo_get($native), 'UTF8')"),
	'imported through fastpath',
	"and stores the object natively");
$user->quit;
wait_for_other_sessions_to_exit();

# ##############################################################################
# The library is newer than the installed extension

$node->safe_psql('postgres', "CREATE EXTENSION lolor VERSION '1.2.3'");
is($node->safe_psql('postgres', "SELECT lolor.is_enabled()"),
	't', "1.2.3 is installed and enabled");
$node->safe_psql('postgres', "SELECT lo_from_bytea(0, 'in 1.2.3 storage')");

($result, $stdout, $stderr) =
  $node->psql('postgres', "DROP EXTENSION lolor");
isnt($result, 0, "the drop is refused while the versions disagree");
like($stderr, qr/the lolor library is version 2\.0\.0 but the installed extension is version 1\.2\.3/,
	"and names both versions");

($result, $stdout, $stderr) = $node->psql('postgres',
	"SET lolor.allow_unsafe_drop = on; DROP EXTENSION lolor");
is($result, 0, "with lolor.allow_unsafe_drop the drop goes through anyway");
check_names_restored("drop with the versions disagreeing");

$node->safe_psql('postgres', "CREATE EXTENSION lolor");
is( $node->safe_psql(
		'postgres',
		"SELECT extversion || ' ' || lolor.is_enabled() FROM pg_extension WHERE extname = 'lolor'"
	),
	'2.0.0 true',
	"the current version installs and enables afterward");

$node->stop;

done_testing();
