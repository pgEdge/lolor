# Installing and Configuring lolor

lolor is supported on Postgres versions 16 and later.

lolor ships with pgEdge Distributed Postgres and pgEdge Enterprise Postgres, so a pgEdge deployment provides the extension for you. The Control Plane installs the lolor package on each node as part of standard cluster setup.

If you manage Postgres yourself, you can compile and install the extension from the [source code](https://github.com/pgEdge/lolor), following the same guidelines as any other Postgres extension built with PGXS.  Make sure that your PATH environment variable includes the directory where `pg_config` (under your PostgreSQL installation) is located.

```
export PATH=/opt/pg16/bin:$PATH

# compile
make USE_PGXS=1
make USE_PGXS=1 install
```

lolor must be loaded at server start. Add it to `shared_preload_libraries` in `postgresql.conf` and restart; `CREATE EXTENSION lolor`, `LOAD 'lolor'` and any call that reaches one of lolor's functions fail with `lolor must be loaded via "shared_preload_libraries"` when the library was loaded on demand; the native `pg_catalog.lo_*` functions are not affected while lolor is not installed or is disabled. The guard that protects large objects when the extension is dropped is an object access hook, which is only in place in every backend when the library is preloaded.

```
shared_preload_libraries = 'lolor'
```

Then connect to your Postgres database as a superuser and create the extension. `CREATE EXTENSION lolor` renames the native large object functions, so lolor refuses the command while any other client session is connected to the database. Use the following command:

```
CREATE EXTENSION lolor;
```

## Configuring lolor

You must set the `lolor.node` parameter on each node in your replication cluster before using the extension. The value can be from 1 to 15 (0 means unset); it is encoded in the four low bits of every large object OID lolor generates, so each node must use a different value.

```
lolor.node = 1
```

You can also change the `search_path` to pick large object related tables from the `lolor` schema:

```
SET search_path=lolor,"$user",public,pg_catalog
```

lolor renames any existing methods in `pg_catalog.lo_*` to `pg_catalog.lo_*_orig`, and new versions of these methods are introduced.  If you remove the extension, the renamed `pg_catalog.lo_*_orig` functions are restored to their initial names.

When you replicate large objects with Spock, the tables `pg_largeobject`, `pg_largeobject_metadata` and `pg_largeobject_description` must belong to your replication set. The third table holds the comment of each object that was migrated from native storage; without it, a `lo_unlink()` leaves the comment behind on the other nodes, and a node that is added or resynchronized later does not receive the comments. Connect to the lolor database and add them with `spock.repset_add_table`:

```sql
-- 'default' is Spock's built-in replication set; subscriptions consume it automatically.
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_description');
```

### Adding a node to a cluster that uses lolor

Create the extension on the new node before it joins the cluster, unless
the cluster runs a Spock 5.0 release that refuses a joiner with lolor
installed; see the note on spock issue 816 below. Add lolor to
`shared_preload_libraries` there, give the node its own `lolor.node` value,
and run `CREATE EXTENSION lolor` in the database. Leave the lolor tables
empty; the initial synchronization copies the large objects into them.

`add_node` subscribes the new node to every existing node, with the
`default`, `default_insert_only` and `ddl_sql` replication sets. On every
existing node the lolor tables must be in `default`. In another set only,
the large objects of that node do not reach the new node. In
`default_insert_only` only, they are copied, but a later change or
`lo_unlink()` is not replicated. Add the tables to `default` on each such
node before the join.

Adding the tables to `default` does not send the changes made before that
to the other nodes. A node whose lolor tables were in another set, or in
none, can hold large objects its peers never received, lack objects they
hold, or hold an older version of one. `add_node` copies the large objects
from the source node only; the subscriptions to the other nodes start at
the join and do not go back. The new node therefore ends up with the
source node's objects, as they are on that node. Before the join, compare
the large objects of the existing nodes. These digests cover the set of
objects, every page of each and the comments, and are equal on nodes that
hold the same objects with the same contents:

```sql
SELECT md5(string_agg(oid::text, ',' ORDER BY oid))
  FROM lolor.pg_largeobject_metadata;
SELECT md5(string_agg(loid::text || ':' || pageno::text || ':' || md5(data),
                      ',' ORDER BY loid, pageno))
  FROM lolor.pg_largeobject;
SELECT md5(string_agg(loid::text || ':' || md5(description), ','
                      ORDER BY loid))
  FROM lolor.pg_largeobject_description;
```

Nodes that differ have to be brought in line first. The digests show that
nodes differ, not which one is right; decide that from what the
applications wrote on each node. Then either recreate the missing or
outdated objects on the nodes that lack them, or copy the three tables
from the node whose contents are current to every other node. On each of
those nodes, with its subscription to that node (`sub_n2_n1` on n2 for
n1):

```sql
SELECT spock.sub_resync_table('sub_n2_n1', 'lolor.pg_largeobject_metadata', true);
SELECT spock.sub_resync_table('sub_n2_n1', 'lolor.pg_largeobject', true);
SELECT spock.sub_resync_table('sub_n2_n1', 'lolor.pg_largeobject_description', true);
SELECT spock.table_wait_for_sync('sub_n2_n1', 'lolor.pg_largeobject_metadata');
SELECT spock.table_wait_for_sync('sub_n2_n1', 'lolor.pg_largeobject');
SELECT spock.table_wait_for_sync('sub_n2_n1', 'lolor.pg_largeobject_description');
```

The third argument truncates the table before the copy, so everything the
node held is replaced, objects the source does not have included.
`sub_resync_table()` returns before the copy is done and the table is
empty meanwhile, hence the waits. Compare the digests again when they
return, and only then join the new node.

Do not leave it to the structure synchronization to create the extension.
Spock replays `CREATE EXTENSION IF NOT EXISTS lolor` on the new node from a
restore session, while the session that adds the node is still connected,
and lolor refuses:

```
ERROR:  cannot create the lolor extension while other sessions are connected to the database
```

The subscription then fails to initialize and the node is not added. On a
node that already has the extension the same statement does nothing.

The Spock 5.0 `add_node` procedure refuses a new node that has lolor
installed, up to the release that fixes
[spock issue 816](https://github.com/pgEdge/spock/issues/816). With an earlier
release, leave the extension out and allow other sessions on the new node
for the time of the join. The setting applies to every session, so the
restore session picks it up. `ALTER SYSTEM` replaces a value stored earlier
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

After the join, check that the lolor tables are in the `default` set on the
new node, and add them as shown above if they are not. The other nodes
subscribe to the new node with the same three sets, so a table in another
set only does not send its large objects to them:

```sql
SELECT relname, set_name FROM spock.tables WHERE nspname = 'lolor';
```

Do this before applications create, change or unlink large objects on the
new node. While the tables are not in `default`, a large object created
there does not reach the other nodes, and a change or `lo_unlink()` made
there is not replicated either. Adding the tables later does not send any
of these.
