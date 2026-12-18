# lolor

lolor is an extension that makes Postgres' Large Objects compatible with Logical Replication.

## Table of Contents
- [lolor Overview](docs/index.md)
- [Building and Installing lolor](docs/install_configure.md)
- [Basic Configuration](README.md#configuring-lolor)
- [Using lolor](docs/using_lolor.md)
- [Dropping the extension](README.md#dropping-the-extension)
- [Limitations](README.md#limitations)
- [Using pg_upgrade with lolor](docs/pg_upgrade_with_lolor.md)
- [Release Notes](docs/lolor_release_notes.md)

PostgreSQL supports large objects as related chunks as described in the [pg_largeobject](https://www.postgresql.org/docs/current/catalog-pg-largeobject.html) table. Large objects provide stream-style access to user data stored in a special large-object structure in the catalog. Large objects stored in catalog tables require special handling during replication; the lolor extension allows for the storage of large objects in non-catalog tables, aiding in replication of large objects.

lolor creates and manages large object related tables in the `lolor` schema:

```
lolor.pg_largeobject
lolor.pg_largeobject_metadata
```

PostgreSQL large objects allow you to store huge files within the database. Each large object is recognised by an OID that is assigned at the time of its creation. lolor stores objects in smaller segments within a separate system table and generates associated OIDs for large objects that are distinct from those of native large objects.

Use of the lolor extension requires Postgres 16 or newer.

### Building and Installing lolor

You can also compile and install the extension from the source code, with the same guidelines as any other Postgres extension constructed using PGXS.
Make sure that your PATH environment variable includes the directory where `pg_config` (under your Postgres installation) is located.

```
export PATH=/usr/pgsql-17/bin:$PATH

# compile
make USE_PGXS=1
# install, might be requiring sudo for the installation step
make USE_PGXS=1 install
```

After installing the lolor extension, add it to `shared_preload_libraries` and restart the server (see [Configuring lolor](#configuring-lolor)), then connect to your Postgres database as a superuser, with no other client session connected to it, and create the extension with the command:

```
CREATE EXTENSION lolor;
```

### Configuring lolor

lolor must be loaded at server start. Add it to `shared_preload_libraries` in
`postgresql.conf` and restart; `CREATE EXTENSION lolor`, `LOAD 'lolor'` and any call that reaches one of lolor's functions fail with `lolor must be loaded via "shared_preload_libraries"` when the library was loaded on demand; the native `pg_catalog.lo_*` functions are not affected while lolor is not installed or is disabled. The guard that protects large
objects when the extension is dropped is an object access hook, which is only
in place in every backend when the library is preloaded.

```
shared_preload_libraries = 'lolor'
```

You must set the `lolor.node` parameter before using the extension. The value can be from 1 to 15 (0 means unset); it is encoded in the four low bits of every large object OID lolor generates, so each node must use a different value.

```
lolor.node = 1
```

You can also change the `search_path` to pick large object related tables from the `lolor` schema:

```
set search_path=lolor,"$user",public,pg_catalog
```

Any existing methods in `pg_catalog.lo_*` are renamed to `pg_catalog.lo_*_orig`, and new versions of these methods are introduced.
If you remove the extension, the renamed `pg_catalog.lo_*_orig` functions are restored to their initial names.

When you replicate large objects with Spock, the tables `pg_largeobject`, `pg_largeobject_metadata` and `pg_largeobject_description` must belong to your replication set. The third table holds the comment of each object that was migrated from native storage; without it, a `lo_unlink()` leaves the comment behind on the other nodes, and a node that is added or resynchronized later does not receive the comments. Connect to the lolor database and add them with `spock.repset_add_table`:

```sql
-- 'default' is Spock's built-in replication set; subscriptions consume it automatically.
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_description');
```

#### Adding a node to a cluster that uses lolor

On the new node, add lolor to `shared_preload_libraries` and give the node
its own `lolor.node` value, on every Spock version. Then run `CREATE
EXTENSION lolor` in the database before the node joins the cluster, unless
the cluster runs a Spock 5 release whose `add_node` refuses a new node with
lolor installed; see the note on spock issue 816 below. Leave the lolor
tables empty; the initial synchronization copies the large objects into
them.

Upgrade every existing node to lolor 2.0.0 first, as described in
[Upgrading to 2.0.0](docs/lolor_release_notes.md#upgrading-to-200).
lolor 1.2.3 has no `lolor.pg_largeobject_description` table, which the
next step adds to `default`, and no `lolor.digest()` or
`lolor._acl_or_null()`, which the checks below use.

`add_node` subscribes the new node to every existing node, with the
`default`, `default_insert_only` and `ddl_sql` replication sets. On every
existing node the lolor tables must be in `default`. In another set only,
the large objects of that node do not reach the new node. In
`default_insert_only` only, they are copied, but a later change or
`lo_unlink()` is not replicated. Add the tables to `default` on each such
node before the join.

Adding the tables to `default` does not replicate the changes made
previously to the other nodes. A node whose lolor tables were in another set, or in
none, can hold large objects its peers never received, lack objects they
hold, or hold an older version of an object. `add_node` copies the large
objects from the source node only; the subscriptions to the other nodes
start at the join and do not go back. The new node therefore ends up with the
source node's objects, as they are on that node. Before the join, compare
the large objects of the existing nodes.

Stop large object activity on every node first, and keep it stopped until
the new node passes the checks after the join. A large object written on
one node while you compare, or while a table is copied, can be missing from
the copy and is then lost on the node that is resynchronized. A large object written after the role
check below can belong to a role the check did not cover, and the join
copies it as it is. Then let replication catch up, on each node:

```sql
SELECT spock.wait_slot_confirm_lsn(NULL, pg_current_wal_insert_lsn());
```

`pg_current_wal_insert_lsn()` includes commits that are still in the WAL
buffers, which `pg_current_wal_lsn()` can miss when `synchronous_commit` is
off.

`lolor.digest()` reads only lolor storage, so it doesn't show a native large
object, and the join doesn't copy one. First check that no existing node holds
native large objects; the following query returns 0 on each node when none
remain:

```sql
SELECT count(*) FROM lolor.native_lo_oids();
```

If a node holds any, migrate them as described in
[Migrating in a cluster that already has several nodes](#migrating-in-a-cluster-that-already-has-several-nodes).
The migration calls move each node's objects into its own lolor tables
only. Do the role checks and the content comparison below before you run
the resynchronization or repair of that procedure, which copies rows
between nodes.

`lolor.digest()` returns one row for each object, with the name of its
owner, its ACL and comment and a digest of its pages. Run it on every node
and compare the output, which is the same on nodes that hold the same
objects with the same contents:

```sql
SELECT * FROM lolor.digest();
```

The tables store the owner, and the roles in the ACL, as role OIDs, and a
copy carries those OIDs as they are. `lolor.digest()` shows names, so also
check the OIDs before you copy the tables. On the node whose tables will be
copied, list every role that its large objects refer to:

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

It lists every owner, grantor and grantee; a grant to `PUBLIC` has no role
and is left out. A row with a NULL `rolname` is a role that no longer
exists. Then, on each node that receives the copy, look up the same OIDs:

```sql
SELECT oid, rolname FROM pg_roles WHERE oid IN (<OIDs from the first query>);
```

Every OID must be there, with the same name as on the first node. Where
one is missing or has another name, a copied object or privilege would
belong to whichever role has that OID on that node, or to none. Do not copy
the tables to such a node; recreate the missing or outdated objects there
instead.

This check covers only the roles that the large objects already refer to. Every
role that can create, own or be granted large objects after the join must also
have the same OID and name on every node, and keep them: lolor records the
role's OID, and on a node where that OID names another role, or none, the
object belongs to that role, or to none. Compare those roles on every node,
the new node included, before the join:

```sql
SELECT oid, rolname FROM pg_roles WHERE rolname IN (<role names>);
```

The new node receives the same copy at the join, so run the lookup there
too, with the OIDs from the source node, before `add_node`. Its roles were
created on a cluster of its own and have its own OIDs. If an OID is missing
or has another name there, the large objects that refer to it get the
wrong owner or privileges on the new node; `lolor.check_orphans()` finds
only the OIDs that match no role. Do not join the node until its roles
match. PostgreSQL can't change a role's OID; rebuild the new node with
`initdb`, create its database and roles in the same order as on the
existing nodes, before any other object, and check again.

Nodes that differ have to be brought in line first. The output shows that
nodes differ, not which one is right; decide that from what the
applications wrote on each node. Then either recreate the missing or
outdated objects on the nodes that lack them, or copy the three tables
from the node whose contents are current to every other node. On each of
those nodes, use its subscription to that node, as listed in
`spock.subscription`; Z0DAN names it `sub_<provider>_<subscriber>`, so on
n2 the subscription to n1 is `sub_n1_n2`:

```sql
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_metadata', true);
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject', true);
SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_description', true);
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_metadata');
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject');
SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_description');
```

The third argument truncates the table before the copy, so everything the
node held is replaced, objects the source does not have included.
`sub_resync_table()` returns before the copy is done and the table is
empty meanwhile, hence the waits; an application that reads a large object
on that node in between gets `large object ... does not exist`. Compare the
output again when they return. Only then join the new node, and let the
applications use large objects again once the new node passes the checks
after the join.

Do not leave it to the structure synchronization to create the extension.
Spock replays `CREATE EXTENSION IF NOT EXISTS lolor` on the new node from a
restore session, while the session that adds the node is still connected,
and lolor refuses:

```
ERROR:  cannot create the lolor extension while other sessions are connected to the database
```

The subscription then fails to initialize and the node is not added. On a
node that already has the extension the same statement does nothing.

The `add_node` procedure of Spock 5.0.15 and earlier refuses a new node
that has lolor installed; see
[spock issue 816](https://github.com/pgEdge/spock/issues/816). It stops in
Phase 1, before it changes any node, with this error:

```
ERROR:  Exiting add_node: Database <name> has the lolor extension installed or remaining lolor user data.
```

On such a release, don't create the extension on the new node; turn on
`lolor.allow_other_sessions` there for the duration of the join instead.
Every session reads this setting, including the restore session that
creates the extension during the join. If you created the extension and
`add_node` stops with this error, run `DROP EXTENSION lolor` and then
`DROP SCHEMA lolor` on the new node before you turn the setting on.
`DROP EXTENSION` leaves the schema behind, and if the schema remains, the
join succeeds but the large objects are not copied to the new node.

`ALTER SYSTEM` replaces a value stored earlier
with `ALTER SYSTEM`, and the reset below removes it; check first whether
`postgresql.auto.conf` already holds the parameter, and if so note the
value to put back. A value set with `ALTER DATABASE` or `ALTER ROLE`
overrides it in the restore session; the second query lists those, and
one that turns the parameter off has to be removed for the time of the
join and set again afterwards:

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

Reset it after the join, whether `add_node` succeeded or failed, or set it
back to the value noted above. The setting is stored in
`postgresql.auto.conf` and stays on across restarts otherwise:

```sql
ALTER SYSTEM RESET lolor.allow_other_sessions;
SELECT pg_reload_conf();
```

A later Spock 5 release that includes the fix for spock issue 816
([spock pull request 817](https://github.com/pgEdge/spock/pull/817))
accepts a new node that has lolor installed with empty tables. When the
source node has lolor and the new node does not, it stops with this error:

```
ERROR:  Exiting add_node: Source node has the lolor extension installed but database <name> on new node does not. This version of lolor cannot be created by the structure synchronization. Please run CREATE EXTENSION lolor on the new node first.
```

On such a release, run `CREATE EXTENSION lolor` on the new node before the
join, as with Spock 6, and leave `lolor.allow_other_sessions` off. The
error tells you which kind of release the cluster runs: if `add_node` stops
with one, follow the steps for that error and run it again.

After the join, check that the lolor tables are in the `default` set on the
new node, and add them as shown above if they are not. The other nodes
subscribe to the new node with the same three sets, so a table in another
set only does not replicate its large objects to them:

```sql
SELECT relname, set_name FROM spock.tables WHERE nspname = 'lolor';
```

Do this before applications create, change or unlink large objects on the
new node. While the tables are not in `default`, those changes are not
replicated to the other nodes. Adding the tables to `default` afterwards
doesn't replicate them either; it only replicates changes made from then
on.

Then run the following on the new node and on the source node, and compare
the output; it must match:

```sql
SELECT * FROM lolor.digest();
```

If `add_node` fails after Phase 1, or the output differs, remove the new
node before you try again. A failed or incomplete join can leave the new
node half configured, and leave replication slots (named `spk_...`) on the
existing nodes that hold WAL while they are inactive. Run the Z0DAN
`remove_node` procedure, from `zodremove.sql`, on the new node, then drop
any slot for the new node that remains on an existing node, and drop and
re-create the database on the new node. Then start again from the
beginning of this section:

```sql
-- on the new node
CALL spock.remove_node('n3', 'host=... dbname=...');
-- on each existing node
SELECT slot_name, active FROM pg_replication_slots;
SELECT pg_drop_replication_slot('<slot for the new node>');
```

### Migrating large objects

Migration is a manual step in both directions. Dropping the extension never
moves data: it is refused while any object remains in lolor storage.

Migrate existing native large objects into lolor storage (requires superuser):

```sql
CREATE EXTENSION lolor;
SELECT lolor.migrate_from_native();
```

To remove the extension, migrate the objects back first:

```sql
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
```

The drop is refused while any object remains in lolor storage, on every path
that reaches the extension (`DROP EXTENSION`, `DROP SCHEMA lolor CASCADE`,
`DROP OWNED BY`). It is also refused while `lolor.pg_largeobject` or
`lolor.pg_largeobject_description` still holds rows that belong to no object,
as happens after `lolor.pg_largeobject_metadata` is emptied by hand; delete
those rows first. The drop itself moves no data; an event trigger puts the
native `pg_catalog.lo_*` names back first, so a normal drop of an enabled lolor
works. An object access hook makes the same checks when the extension is
deleted, and also refuses if lolor is still enabled at that point, for example
because event triggers are turned off. To discard whatever
is in lolor storage instead, a superuser can set `lolor.allow_unsafe_drop = on`
for the session that runs the drop. It skips every check, but the drop still
puts the native function names back, and stops with the error if a rename
fails, so that it can be tried again. Other sessions may be connected during
such a drop; they must reconnect before they use large objects again. If the
`lo_on_drop_extension` event trigger is disabled, nothing is renamed and the
drop warns that the names are still parked.

If the rename keeps failing, something else holds a name the drop needs,
for example a `pg_catalog.lolor_<name>` function that is not lolor's own.
Either remove or rename whatever holds the name and run the drop again, or,
with `lolor.allow_unsafe_drop` still on for the session, disable the
`lo_on_drop_extension` event trigger, drop, and rename the
`pg_catalog.lo*_orig` functions back by hand, `loread_orig` and
`lowrite_orig` included; the drop warns in that case. Without the setting
the drop is refused while lolor is enabled.

While lolor is enabled, a normal drop renames the native functions back, so
it has the same requirements as `lolor.disable()`: no other session connected
to the database, and a client session. A disabled lolor renames nothing, and
the drop has no such requirement.

Both directions preserve original OIDs, owners, ACLs, comments and data, and
copy pages verbatim so sparse large objects stay sparse. Moving an object to
native storage also reinstates its `pg_shdepend` entries, so `DROP ROLE`,
`REASSIGN OWNED` and `DROP OWNED` continue to see it.

`migrate_to_native()` does not require lolor to be enabled; it operates on the
catalogs directly.

`migrate_from_native()` does not check whether lolor is enabled. If lolor is
disabled, the objects still move into lolor storage, and the native
`pg_catalog.lo_*` functions then report that they do not exist. No data is
lost; the objects are reachable again after `lolor.enable()`. Enable lolor
before migrating so that applications never see that state.

Security labels on large objects cannot be represented in lolor storage and
cannot be reinstated without their label provider, so `migrate_from_native()`
refuses rather than discarding them. Remove them first if you hit this.

A helper supports verifying a migration across nodes:

```sql
SELECT * FROM lolor.digest();         -- per-object checksum, compare across nodes
```

Two helpers find and repair objects whose roles have been dropped:

```sql
SELECT * FROM lolor.check_orphans();  -- objects referring to a dropped role
SELECT lolor.fix_orphans('some_role');  -- reassign them and drop dead ACL entries
```

When the spock extension is installed, both migration functions run under
`spock.repair_mode()`, so the row-shuffling migration DML is **not**
replicated to other nodes. This is essential for `migrate_to_native()`: its
deletes from the lolor tables would otherwise replicate while the native
re-creation stayed local, destroying large objects on the other nodes.

Even with spock, migration is refused if a non-spock logical replication slot
(e.g. `pgoutput`, `wal2json`) exists, since repair mode only suppresses spock's
own output plugin and those consumers would still decode the migration DML:
`migrate_to_native()` raises an `ERROR`, while `migrate_from_native()` warns and
returns -1 without doing anything. Drop the offending slots before migrating.
The check identifies spock's slots by their `spock_output` plugin.

Without spock, the migration DML cannot be excluded from logical decoding, so
both functions refuse to migrate while logical replication slots exist in the
database: `migrate_from_native()` raises a `WARNING` and returns -1 without
doing anything (0 is reserved for "nothing to migrate"), while
`migrate_to_native()` raises an `ERROR`. Drop all logical replication slots before
migrating; merely disabling a subscription is not sufficient, since its slot
retains the changes and delivers them when replication resumes.

A logical replication slot created while a migration runs waits for the
migration to commit and does not decode it. Two cases are not covered:

- On PostgreSQL 16.0 to 16.3, a new slot can skip that wait by starting from
  a snapshot that another slot saved. On those versions both functions refuse
  while a logical replication slot exists in any database of the cluster.
  Update to 16.4 or later.
- A slot copied with `pg_copy_logical_replication_slot()` from a slot in
  another database starts where the original was and does decode the
  migration. Do not copy slots into a database while it migrates.

#### Migrating in a cluster that already has several nodes

Native large objects are never replicated, so before migration each node holds
only the objects that were created on that node. Migration moves those objects
into that node's lolor tables and does not replicate the rows. An object that
existed on one node is therefore still on only that node afterwards. lolor
replicates changes made from then on, so a later write to that object, or an
unlink of it, reaches the other nodes as a change to rows they do not have.

Before migrating, count the objects on every node, both those still in native
storage and any already in lolor storage, to see which nodes hold any:

```sql
SELECT (SELECT count(*) FROM lolor.native_lo_oids()) AS native,
       (SELECT count(*) FROM lolor.pg_largeobject_metadata) AS lolor;
```

How to proceed depends on where the native objects are:

- If the database has a single node, install lolor and migrate first, and add
  the other nodes afterwards. The initial synchronization of a new node copies
  the lolor tables, because they are in the replication set.
- If every node holds the same native objects, for example because the nodes
  were restored from one backup, migrate on each node. The lolor tables then
  match without any copying.
- If one node holds every object, in either storage, migrate on each node
  that holds native objects, then resynchronize the lolor tables on each other node from that
  node. The resynchronization replaces the other node's copy of each table:

    ```sql
    SELECT spock.sub_resync_table('mysub', 'lolor.pg_largeobject_metadata');
    SELECT spock.sub_resync_table('mysub', 'lolor.pg_largeobject');
    SELECT spock.sub_resync_table('mysub', 'lolor.pg_largeobject_description');
    ```

    These calls return before the copy finishes, and each table is empty
    until its copy completes. Wait for the copies before you compare the
    nodes:

    ```sql
    SELECT spock.sub_wait_for_sync('mysub');
    ```

- If different nodes hold different objects, no node has the complete set and
  a resynchronization would discard objects. Migrated objects keep their OIDs,
  and a repair cannot keep two different objects under one OID, so check for
  shared OIDs first. On every node, collect the OIDs in both storages:

    ```sql
    SELECT oid FROM lolor.native_lo_oids()
    UNION
    SELECT oid FROM lolor.pg_largeobject_metadata;
    ```

  On each node, pass the other nodes' OIDs to the migration, as in
  `SELECT lolor.migrate_from_native(peer_oids => ARRAY[...])`. The migration
  refuses if any of those OIDs is also a native object on this node. Then copy
  the rows that only one node has to the others, in all three lolor tables,
  without deleting or overwriting any row. With ACE, run `table-diff` and then
  `table-repair --bidirectional` on each table; a repair from one source of
  truth would delete the objects that only the other nodes hold. If the diff
  shows a row that differs between nodes, stop and resolve it by hand.

In every case, stop large object activity until the nodes agree. Check the
result of each migration call: it returns the number of objects it moved, and
-1 when it refused to run because of a logical replication slot, in which case
nothing moved. Finish by comparing `lolor.digest()` across the nodes. It
reports each object's owner, ACL and comment, and a hash of its pages that
includes each page number, so matching output means the lolor tables hold the
same objects.

### Dropping the extension

In a replicated cluster the lolor tables are published, subscribed, or both,
and the drop is refused while any of that is still true: the drop itself
would succeed, but the other side would keep sending or expecting rows for
tables this node no longer has. Disabling a subscription is not enough:
the check looks at which replication sets, publications and subscriptions
include the tables, not at whether replication is running. Take the tables
out of replication instead. With spock this leaves replication of every
other table in place. With native logical replication, step 4 drops the
subscriptions that point at the node, which stops replication of their
other tables too until they are created again.

Plan a maintenance window. Both the migration and the drop refuse to run
while any other client session is connected to the database, so the
applications have to be stopped anyway. Then work in this order:

1. Disconnect every application from the database on every node, and let
   replication catch up. From here until every node has finished, make no
   large object changes on any node, from an administrator's session
   either: once the tables leave replication, a change made on one node no
   longer reaches the others, and the nodes would migrate different data.
   Then confirm the nodes agree:

   ```sql
   SELECT * FROM lolor.digest();   -- run on every node; the output must match
   ```

2. Stop publishing the tables. With Spock, remove them from the replication
   set on every provider node that publishes them, the reverse of the setup
   above:

   ```sql
   SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject');
   SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject_metadata');
   SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject_description');
   ```

   With native logical replication, drop them from the publication instead:

   ```sql
   ALTER PUBLICATION mypub DROP TABLE lolor.pg_largeobject, lolor.pg_largeobject_metadata,
       lolor.pg_largeobject_description;
   ```

   A publication created `FOR TABLES IN SCHEMA lolor` drops them with
   `ALTER PUBLICATION mypub DROP TABLES IN SCHEMA lolor`. A `FOR ALL
   TABLES` publication publishes them for as long as it exists: drop it,
   or recreate it with an explicit table list.

3. Stop subscribing to them. A node that synchronized the tables when its
   spock subscription was created still counts them as replicated; refresh
   the subscription on that node so it forgets tables that are no longer in
   the provider's replication sets:

   ```sql
   SELECT spock.sub_alter_sync('mysub');
   ```

   A native subscription is refreshed with:

   ```sql
   ALTER SUBSCRIPTION mysub REFRESH PUBLICATION;
   ```

   From here no node publishes the tables and no subscription expects
   changes for them, so the order in which the nodes finish the last step
   does not matter.

4. On each node, connecting to it directly as the only client session,
   migrate the data out and drop the extension. With spock the migration
   runs in repair mode and is not replicated:

   ```sql
   SELECT lolor.migrate_to_native();
   DROP EXTENSION lolor;
   ```

   The migration refuses while a logical replication slot of any plugin
   other than spock's exists in the database, and a native subscription
   keeps its slot on the publisher even when refreshed or disabled. Drop
   the native subscriptions that point at the node, which removes their
   slots, before migrating there. Keep the applications disconnected until
   every node has finished and the subscriptions are created again, and
   create them `WITH (copy_data = false)`: the subscriber already holds the
   data, so the default copy would fail on a duplicate key or add the rows
   a second time. A change made to a published table while its
   subscription was gone does not reach the subscriber; bring that table
   back in line by hand before replication resumes.

   Where a connection that never uses large objects is always present,
   such as an HA manager's, a superuser can set
   `lolor.allow_other_sessions = on` in the session that runs these
   statements; see [Limitations](#limitations).

Without replication there is a single node: disconnect the applications,
then run `lolor.migrate_to_native()` and `DROP EXTENSION lolor` as the only
client session.

### Security

`lo_import()` and `lo_export()` read and write files on the server host. As in
core PostgreSQL, `EXECUTE` on them is revoked from `PUBLIC`; grant it
deliberately if a non-superuser needs server-side file access.

Versions 1.0 through 1.2.3 left these two functions executable by every
database user. Upgrading to 2.0.0 revokes the privilege; see the release notes.

### Limitations

- Native large object functionality cannot be used while you are using the lolor extension.
- lolor does not support the following statements against objects held in lolor storage: `ALTER LARGE OBJECT`, `GRANT ON LARGE OBJECT`, `COMMENT ON LARGE OBJECT`, and `REVOKE ON LARGE OBJECT`. Owners, ACLs and comments set while an object was in native storage are preserved across migration in both directions.
- `lolor.enable()`, `lolor.disable()`, the migration functions, `CREATE EXTENSION lolor`, and dropping the extension while lolor is enabled, refuse while any other session is connected to the database, the same rule as `ALTER DATABASE ... RENAME`: a renamed function keeps its OID, so a session that already resolved the `lo_*` functions would otherwise keep calling the previous implementation, and the row movement cannot be made atomic for other backends either. The calling session must reconnect after `enable()` or `disable()`. They also refuse to run from anything but a client session, so replicated DDL cannot drive them from an apply worker. Only client sessions count: background workers such as replication apply workers do not call the `lo_*` functions by name. To count reliably, each of these operations takes an exclusive lock on the database first, so a new connection to it waits until the operation's transaction ends. In single-user mode they run without the session check. Where a connection that never uses large objects is always present, such as an HA manager's (Patroni keeps two), a superuser can set `lolor.allow_other_sessions = on` for the session that runs the operation. It skips only the count; the locks and the client-session requirement stay. Every call of a native or lolor large object function checks that the function is still the one in use, so a connected session that used large objects before the switch gets an error telling it to reconnect, rather than reading or writing the store that is no longer in use. The calls also take a lock that these operations take exclusively, so on the primary an operation waits for transactions that are using large objects, and calls made during it wait for it to finish. With the setting on, an idle transaction that used large objects makes the operation wait, and new large object calls queue behind it; set `lock_timeout` in the session that runs it to bound the wait. Without the setting, the operation refuses at once instead of waiting. It also refuses if, when it starts, a prepared transaction that used large objects is pending. A transaction that is prepared while the operation is already waiting keeps the lock, and the operation then waits until that transaction is committed or rolled back with `COMMIT PREPARED` or `ROLLBACK PREPARED`, or until `lock_timeout` ends the wait. A view, column default or `BEGIN ATOMIC` function body that calls a large object function keeps the function it was created with, and fails after a switch until it is re-created.
- The loaded library and the installed extension must be the same version for `lolor.enable()`, `lolor.disable()`, the migration functions, `lolor.check_orphans()`, `lolor.fix_orphans()` and dropping the extension. After installing new library files, run `ALTER EXTENSION lolor UPDATE` in each database before using them; until then they refuse and name both versions.
- Objects in lolor storage are rows in ordinary tables and so cannot participate in `pg_shdepend`. `DROP ROLE`, `DROP OWNED BY` and `REASSIGN OWNED BY` do not see them: a role that owns them or appears in their ACL can be dropped without a warning, and `REASSIGN OWNED` / `DROP OWNED` leave them untouched. Before dropping a role, run `REASSIGN OWNED BY` or `DROP OWNED BY` in each database that has lolor, then `DROP ROLE`. For the role that owns the extension use `REASSIGN OWNED BY`: `DROP OWNED BY` would remove the extension too, and is refused while any object remains in lolor storage. Afterwards run `lolor.check_orphans()` in each such database and repair anything it reports with `lolor.fix_orphans(new_owner)`; `lolor.migrate_to_native()` refuses while orphans exist.
- Dropping lolor is refused while `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` or `lolor.pg_largeobject_description` is in a spock replication set, a publication or a subscription on this node, or was synchronized to this node through a spock subscription, whichever way the drop is spelled. The drop itself would succeed; what breaks is replication afterwards, since the other side keeps sending rows for a table this node no longer has. Remove the tables from the replication set, publication or subscription first, then migrate the objects out and drop. The refusal is enforced when the tables are deleted, not only by the event trigger, so disabling event triggers does not get around it. A spock subscriber knows the tables as replicated only from their initial synchronization; a table added to a replication set later is not seen by the check on that node. The step-by-step order is in [Dropping the extension](#dropping-the-extension).
- Role OIDs come from a cluster-wide counter that wraps around, so a new role can receive a dropped role's OID and silently become the owner or grantee of that role's orphaned objects. This cannot be detected after the fact, which is another reason to run `lolor.check_orphans()` promptly after dropping roles.
- Large object migration is node-local. Native large objects live in `pg_catalog.pg_largeobject`, which is never replicated, so each node holds an independent set and `migrate_from_native()` migrates only the local node's objects; with spock installed, the migration DML runs in repair mode and is not replicated. Run the migration on every node that holds native large objects, connecting to each node directly. It refuses to run inside an apply worker, so sending it through DDL replication fails on every subscriber. Migrated objects keep their original native OIDs, which are not node-encoded: if different nodes hold different objects under the same OID, the nodes' lolor contents will diverge and later replicated changes to those objects can conflict. Newly created large objects are collision-free, since new OIDs are node-encoded via `lolor.node` and checked against existing rows. To make that hazard an error rather than silent divergence, collect the other nodes' OIDs with `lolor.native_lo_oids()` and pass them in: `SELECT lolor.migrate_from_native(peer_oids => ARRAY[...])` refuses when any of them collide. Migration does not copy objects between nodes: an object that existed natively on only one node is, after migration, in only that node's lolor tables, and a later replicated change to it finds no row on the other nodes. After migrating every node, compare `lolor.digest()` across nodes to confirm they converged.
- Install, update and remove lolor on each node separately. With Spock 5, automatic DDL replication (`spock.enable_ddl_replication`) sends `CREATE EXTENSION lolor`, `ALTER EXTENSION lolor UPDATE` and `DROP EXTENSION lolor` to the other nodes, where lolor refuses the create and the drop inside the apply worker; the other nodes record the failure in `spock.exception_log` while the node that ran the statement reports success. Turn the setting off in the session that runs these statements. Spock 6 keeps these statements on the node where they are issued.
