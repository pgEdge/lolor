# Adding a Node to a Cluster That Uses LOLOR

On the new node, add LOLOR to `shared_preload_libraries` and give the node its
own `lolor.node` value, on every Spock version. Then run `CREATE EXTENSION
lolor` in the database before the node joins the cluster, unless the cluster
runs a Spock release whose `add_node` refuses a new node with LOLOR installed,
such as Spock 5.0; see below. Leave the LOLOR tables empty; the initial
synchronization copies the large objects into them.

Upgrade every existing node to LOLOR version 2.0.0 first, as described in
[Upgrading to 2.0.0](../install_configure/upgrading.md). LOLOR version 1.2.3
has no `lolor.pg_largeobject_description` table, which the next step adds to
`default`, and no `lolor.digest()` or `lolor._acl_or_null()`, which the checks
below use.

`add_node` subscribes the new node to every existing node, with the `default`,
`default_insert_only` and `ddl_sql` replication sets. On every existing node
the LOLOR tables must be in `default`. In another set only, the large objects
of that node do not reach the new node. In `default_insert_only` only, they are
copied, but a later change or `lo_unlink()` is not replicated. Add the tables
to `default` on each such node before the join.

Adding the tables to `default` does not replicate the changes made previously
to the other nodes. A node whose LOLOR tables were in another set, or in none,
can hold large objects its peers never received, lack objects they hold, or
hold an older version of an object. `add_node` copies the large objects from
the source node only; the subscriptions to the other nodes start at the join
and do not go back. The new node therefore ends up with the source node's
objects, as they are on that node. Before the join, compare the large objects
of the existing nodes.

Stop large object activity on every node first, and keep it stopped until the
new node passes the checks after the join. A large object written on one node
while you compare, or while a table is copied, can be missing from the copy and
is then lost on the node that is resynchronized. A large object written after
the role check below can belong to a role the check did not cover, and the join
copies it as it is. Then let replication catch up, on each node:

```sql
SELECT spock.wait_slot_confirm_lsn(NULL, pg_current_wal_insert_lsn());
```

`pg_current_wal_insert_lsn()` includes commits that are still in the WAL
buffers, which `pg_current_wal_lsn()` can miss when `synchronous_commit` is
off.

`lolor.digest()` reads only LOLOR storage, so it doesn't show a native large
object, and the join doesn't copy one. First check that no existing node holds
native large objects; the following query returns 0 on each node when none
remain:

```sql
SELECT count(*) FROM lolor.native_lo_oids();
```

If a node holds any, migrate them as described in
[Migrating in a cluster that already has several nodes](migrating.md#migrating-in-a-cluster-that-already-has-several-nodes).
The migration calls move each node's objects into its own LOLOR tables only.
Do the role checks and the content comparison below before you run the
resynchronization or repair of that procedure, which copies rows between
nodes.

`lolor.digest()` returns one row for each object, with the name of its owner,
its ACL and comment and a digest of its pages. Run it on every node and compare
the output, which is the same on nodes that hold the same objects with the same
contents:

```sql
SELECT * FROM lolor.digest();
```

The tables store the owner, and the roles in the ACL, as role OIDs, and a copy
carries those OIDs as they are. `lolor.digest()` shows names, so also check the
OIDs before you copy the tables. On the node whose tables will be copied, list
every role that its large objects refer to:

```sql
SELECT DISTINCT x.roleid, r.rolname
  FROM lolor.pg_largeobject_metadata m
  LEFT JOIN LATERAL aclexplode(lolor._acl_or_null(m.lomacl)) a ON true
  CROSS JOIN LATERAL (VALUES (m.lomowner), (a.grantor), (a.grantee))
             x(roleid)
  LEFT JOIN pg_roles r ON r.oid = x.roleid
 WHERE x.roleid <> 0
 ORDER BY 1;
```

It lists every owner, grantor and grantee; a grant to `PUBLIC` has no role and
is left out. A row with a NULL `rolname` is a role that no longer exists. Then,
on each node that receives the copy, look up the same OIDs:

```sql
SELECT oid, rolname FROM pg_roles WHERE oid IN (<OIDs from the first query>);
```

Every OID must be there, with the same name as on the first node. Where one is
missing or has another name, a copied object or privilege would belong to
whichever role has that OID on that node, or to none. Do not copy the tables to
such a node; recreate the missing or outdated objects there instead.

This check covers only the roles that the large objects already refer to. Every
role that can create, own or be granted large objects after the join must also
have the same OID and name on every node, and keep them: LOLOR records the
role's OID, and on a node where that OID names another role, or none, the
object belongs to that role, or to none. Compare those roles on every node, the
new node included, before the join:

```sql
SELECT oid, rolname FROM pg_roles WHERE rolname IN (<role names>);
```

The new node receives the same copy at the join, so run the lookup there too,
with the OIDs from the source node, before `add_node`. Its roles were created
on a cluster of its own and have its own OIDs. If an OID is missing or has
another name there, the large objects that refer to it get the wrong owner or
privileges on the new node; `lolor.check_orphans()` finds only the OIDs that
match no role. Do not join the node until its roles match. PostgreSQL can't
change a role's OID; rebuild the new node with `initdb`, create its database
and roles in the same order as on the existing nodes, before any other object,
and check again.

Nodes that differ have to be brought in line first. The output shows that nodes
differ, not which one is right; decide that from what the applications wrote on
each node. Then either recreate the missing or outdated objects on the nodes
that lack them, or copy the three tables from the node whose contents are
current to every other node. On each of those nodes, use its subscription to
that node, as listed in `spock.subscription`; Z0DAN names it
`sub_<provider>_<subscriber>`, so on n2 the subscription to n1 is `sub_n1_n2`:

```sql
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_metadata', true);
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject', true);
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_description', true);
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_metadata');
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject');
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_description');
```

The third argument truncates the table before the copy, so everything the node
held is replaced, objects the source does not have included.
`sub_resync_table()` returns before the copy is done and the table is empty
meanwhile, hence the waits; an application that reads a large object on that
node in between gets `large object ... does not exist`. Compare the output
again when they return. Only then join the new node, and let the applications
use large objects again once the new node passes the checks after the join.

Do not leave it to the structure synchronization to create the extension. Spock
replays `CREATE EXTENSION IF NOT EXISTS lolor` on the new node from a restore
session, while the session that adds the node is still connected, and LOLOR
refuses:

```
ERROR:  cannot create the lolor extension while other sessions are connected to the database
```

The subscription then fails to initialize and the node is not added. On a node
that already has the extension the same statement does nothing.

The `add_node` procedure of Spock 5.0 refuses a new node that has LOLOR
installed. It stops in Phase 1, before it changes any node, with this error:

```
ERROR:  Exiting add_node: Database <name> has the lolor extension installed or remaining lolor user data.
```

On Spock 5.0, don't create the extension on the new node; turn on
`lolor.allow_other_sessions` there for the duration of the join instead. Every
session reads this setting, including the restore session that creates the
extension during the join. If you created the extension and `add_node` stops
with this error, run `DROP EXTENSION lolor` and then `DROP SCHEMA lolor` on the
new node before you turn the setting on. `DROP EXTENSION` leaves the schema
behind, and if the schema remains, the join succeeds but the large objects are
not copied to the new node.

`ALTER SYSTEM` replaces a value stored earlier with `ALTER SYSTEM`, and the
reset below removes it; check first whether `postgresql.auto.conf` already
holds the parameter, and if so note the value to put back. A value set with
`ALTER DATABASE` or `ALTER ROLE` overrides it in the restore session; the
second query lists those, and one that turns the parameter off has to be
removed for the time of the join and set again afterwards:

```sql
SELECT setting FROM pg_file_settings
 WHERE name = 'lolor.allow_other_sessions'
   AND sourcefile LIKE '%postgresql.auto.conf';
SELECT d.datname, r.rolname, s.setconfig
  FROM pg_db_role_setting s
  LEFT JOIN pg_database d ON d.oid = s.setdatabase
  LEFT JOIN pg_roles r ON r.oid = s.setrole
 WHERE array_to_string(s.setconfig, ',') LIKE '%lolor.allow_other_sessions%';
ALTER SYSTEM SET lolor.allow_other_sessions = on;
SELECT pg_reload_conf();
```

Reset it after the join, whether `add_node` succeeded or failed, or set it back
to the value noted above. The setting is stored in `postgresql.auto.conf` and
stays on across restarts otherwise:

```sql
ALTER SYSTEM RESET lolor.allow_other_sessions;
SELECT pg_reload_conf();
```

A Spock release whose `add_node` accepts a new node with LOLOR installed, as
long as its LOLOR tables are empty, instead refuses a new node without LOLOR
when the source node has it. It also stops in Phase 1, with an error that ends
as follows:

```
Please run CREATE EXTENSION lolor on the new node first.
```

On such a release, run `CREATE EXTENSION lolor` on the new node before the
join, and leave `lolor.allow_other_sessions` off. Neither error changes any
node, so if you are not sure which kind of release the cluster runs, run
`add_node`, follow the steps for the error it reports, and run it again.

After the join, check that the LOLOR tables are in the `default` set on the new
node, and add them as shown in
[Configuring LOLOR for Replication](../install_configure/index.md#configuring-lolor-for-replication) if they are not.
The other nodes subscribe to
the new node with the same three sets, so a table in another set only does not
replicate its large objects to them:

```sql
SELECT relname, set_name FROM spock.tables WHERE nspname = 'lolor';
```

Do this before applications create, change or unlink large objects on the new
node. While the tables are not in `default`, those changes are not replicated
to the other nodes. Adding the tables to `default` afterwards doesn't replicate
them either; it only replicates changes made from then on.

Then run the following on the new node and on the source node, and compare the
output; it must match:

```sql
SELECT * FROM lolor.digest();
```

If `add_node` fails after Phase 1, or the output differs, remove the new node
before you try again. A failed or incomplete join can leave the new node half
configured, and leave replication slots (named `spk_...`) on the existing
nodes that hold WAL while they are inactive. Run the Z0DAN `remove_node`
procedure, from `zodremove.sql`, on the new node, then drop any slot for the
new node that remains on an existing node, and drop and re-create the database
on the new node. Then start again from the beginning of this section:

```sql
-- on the new node
CALL spock.remove_node('n3', 'host=... dbname=...');
-- on each existing node
SELECT slot_name, active FROM pg_replication_slots;
SELECT pg_drop_replication_slot('<slot for the new node>');
```
