# lolor - Managing Large Objects for Logical Replication

[lolor](https://github.com/pgEdge/lolor) is an extension that makes Postgres-style large objects compatible with logical Replication.

Postgres supports large objects as related chunks as described in the [pg_largeobject](https://www.postgresql.org/docs/current/catalog-pg-largeobject.html) table. Large objects provide stream-style access to user data stored in a special large-object structure in the catalog. Large objects stored in catalog tables require special handling during replication; the lolor extension allows for the storage of large objects in non-catalog tables, aiding in replication of large objects.

lolor creates and manages large object related tables in the `lolor` schema:

```
lolor.pg_largeobject
lolor.pg_largeobject_metadata
```

Postgres large objects allow you to store large files within the database. Each large object is recognised by an OID that is assigned at the time of its creation. lolor stores objects in smaller segments within a separate system table and generates associated OIDs for large objects that are distinct from those of native large objects.

Use of the `lolor` extension requires Postgres 16 or newer.


## Migrating large objects

Migration is a manual step in both directions: you decide when to move
existing large objects into lolor storage, and you move them back before
dropping the extension.  Dropping the extension never moves data: it is
refused while any object remains in lolor storage.

### Native to lolor (manual)

If your database already contains native Postgres large objects, call
`migrate_from_native()` after enabling the extension.  The migration preserves
original OIDs, owners, ACLs, and data, so existing application references remain
valid.

```sql
CREATE EXTENSION lolor;
SELECT lolor.migrate_from_native();
```

The function returns the number of large objects migrated.  It is safe to call
when there are no native large objects.  This step is intentionally not
automatic: it requires superuser privileges and should be performed during a
maintenance window.

### Lolor to native (before DROP EXTENSION)

Move the large objects back to native Postgres storage, then drop the
extension:

```sql
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
```

Both paths preserve OIDs, owners, ACLs, comments and data, and copy pages
verbatim so sparse large objects stay sparse. Moving an object to native
storage also reinstates its `pg_shdepend` entries, so `DROP ROLE`, `REASSIGN
OWNED` and `DROP OWNED` continue to see it.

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

`lolor.enable()` and `lolor.disable()` refuse while
any other session is connected to the database, and refuse to run from
anything but a client session. Reconnect client sessions after `enable()` or
`disable()`: libpq caches the large object function OIDs per connection.
If a connection that does not use large objects is always present, such as
an HA manager's, a superuser can set `lolor.allow_other_sessions = on` for
the session that runs them; see [Limitations](#limitations).

Two helpers find and repair objects whose roles have been dropped:

```sql
SELECT * FROM lolor.check_orphans();  -- objects referring to a dropped role
SELECT lolor.fix_orphans('some_role');  -- reassign them and drop dead ACL entries
```

When the spock extension is installed, both migration functions run under
`spock.repair_mode()`, so the row-shuffling migration DML is **not** replicated
to other nodes.  This is essential for `migrate_to_native()`: its deletes from
the lolor tables would otherwise replicate while the native re-creation stayed
local, destroying large objects on the other nodes.

Even with spock, migration is refused if a non-spock logical replication slot
(e.g. `pgoutput`, `wal2json`) exists, since repair mode only suppresses spock's
own output plugin and those consumers would still decode the migration DML:
`migrate_to_native()` raises an `ERROR`, while `migrate_from_native()` warns and
returns -1 without doing anything.  Drop the offending slots before migrating.
The check identifies spock's slots by their `spock_output` plugin.

Without spock, the migration DML cannot be excluded from logical decoding, so
both functions refuse to migrate while logical replication slots exist in the
database: `migrate_from_native()` raises a `WARNING` and returns -1 without
doing anything (0 is reserved for "nothing to migrate"), while
`migrate_to_native()` raises an `ERROR`.  Drop all logical replication slots before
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

### Migrating in a cluster that already has several nodes

Native large objects are never replicated, so before migration each node holds
only the objects that were created on that node. Migration moves those objects
into that node's lolor tables and does not replicate the rows. An object that
existed on one node is therefore still on only that node afterwards. lolor
replicates changes made from then on, so a later write to that object, or an
unlink of it, reaches the other nodes as a change to rows they do not have.

Native OIDs are not node-encoded. Each node assigns them from its own counter,
so two nodes can hold different objects under the same OID. Compare the
content of every object on every node before you migrate or copy anything.
The node that holds the most objects does not necessarily hold the right ones.

If the database has a single node, install lolor and migrate first, and add
the other nodes afterwards. The initial synchronization of a new node copies
the lolor tables, because they are in the replication set.

In a cluster that already has several nodes, use the following procedure:

1. Stop large object activity on every node, and keep it stopped until the
    last step succeeds. Then let replication catch up on each node:

    ```sql
    SELECT spock.wait_slot_confirm_lsn(NULL, pg_current_wal_insert_lsn());
    ```

2. On every node, list each object in both storages. The first half of the
    following query reads native storage and returns the same columns as
    `lolor.digest()`, which reads lolor storage. Each row shows the owner,
    ACL, comment, size and a hash of the pages:

    ```sql
    SELECT 'native' AS storage, m.oid AS loid,
           pg_get_userbyid(m.lomowner) AS lomowner, m.lomacl,
           obj_description(m.oid, 'pg_largeobject') AS description,
           coalesce(sum(g.npages), 0)::bigint AS npages,
           coalesce(sum(g.nbytes), 0)::bigint AS nbytes,
           md5(coalesce(string_agg(g.grp || ':' || g.hash, ','
                                   ORDER BY g.grp), '')) AS digest
      FROM pg_catalog.pg_largeobject_metadata m
      LEFT JOIN (SELECT d.loid, d.pageno / 100000 AS grp,
                        count(*) AS npages, sum(length(d.data)) AS nbytes,
                        md5(string_agg(d.pageno || ':' || md5(d.data), ','
                                       ORDER BY d.pageno)) AS hash
                   FROM pg_catalog.pg_largeobject d
                  GROUP BY d.loid, d.pageno / 100000) g ON g.loid = m.oid
     GROUP BY m.oid, m.lomowner, m.lomacl
    UNION ALL
    SELECT 'lolor', * FROM lolor.digest()
     ORDER BY loid;
    ```

3. Compare the output of all nodes, ignoring the `storage` column. Each OID
    falls into one of the following cases:

    - Every node that holds the OID shows the same row; the nodes hold the
      same object.
    - Only some nodes hold the OID; step 7 copies it to the other nodes.
    - Two nodes show different rows for the OID; the nodes hold different
      objects, or different versions of one object, under one OID.

    If any OID falls into the last case, stop here. Do not migrate,
    resynchronize or repair; each of those keeps only one of the objects.
    Resolve each such OID by hand, deciding from what the applications wrote
    which object each node should hold. For example, re-create one of the
    objects under an OID that no node uses, and update the application's
    references to it. Then start again from step 1.

4. On every node, collect the OIDs that the node holds in both storages:

    ```sql
    SELECT oid FROM lolor.native_lo_oids() AS n(oid)
    UNION
    SELECT oid FROM lolor.pg_largeobject_metadata;
    ```

5. On each node that holds native objects, connect directly and migrate
    them. In `peer_oids`, pass the OIDs from step 4 of every other node.
    Leave out each OID that step 3 showed as the same object on this node.
    The migration refuses if any of the OIDs you pass is a native object on
    this node. If no OID remains, pass `ARRAY[]::oid[]`:

    ```sql
    SELECT lolor.migrate_from_native(peer_oids => ARRAY[...]::oid[]);
    ```

    The call returns the number of objects it moved. It returns -1 when it
    refused to run because of a logical replication slot; in that case
    nothing moved.

6. Run `lolor.digest()` on every node and compare the output. Every OID that
    two nodes hold must show the same row; if one doesn't, stop and resolve
    it as in step 3. Before you copy rows between nodes, also run the role
    checks described in
    [Adding a node to a cluster that uses lolor](install_configure.md#adding-a-node-to-a-cluster-that-uses-lolor).
    Those checks confirm that each role OID names the same role on the
    source node and on each node that receives the copy.

7. Copy the objects that only some nodes hold. If one node now holds every
    object, resynchronize the lolor tables on each other node from that
    node. On each of those nodes, use its subscription to the source node;
    on n2 the subscription to n1 is `sub_n1_n2`:

    ```sql
    SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_metadata', true);
    SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject', true);
    SELECT spock.sub_resync_table('sub_n1_n2', 'lolor.pg_largeobject_description', true);
    SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_metadata');
    SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject');
    SELECT spock.table_wait_for_sync('sub_n1_n2', 'lolor.pg_largeobject_description');
    ```

    The resynchronization truncates each table and copies the source node's
    rows. Each table is empty until its copy completes, hence the waits.

    If no node holds every object, a resynchronization would discard
    objects. Copy the rows that only one node has to the others, in all
    three lolor tables, without deleting or overwriting any row. With ACE,
    run `table-diff` and then `table-repair --bidirectional` on each table.
    A repair from one source of truth would delete the objects that only
    the other nodes hold. If the diff shows a row that differs between
    nodes, stop and resolve it by hand.

8. Run `lolor.digest()` on every node and compare the output; it must match
    on every node. Then let the applications use large objects again.

`lolor.digest()` reports each object's owner, ACL and comment, and a hash of
its pages that includes each page number. Matching output means the lolor
tables hold the same objects.

## Dropping the extension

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
    set on every provider node that publishes them:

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
    runs in repair mode and is not replicated. With Spock 5, also turn off
    automatic DDL replication for the drop. Otherwise Spock sends the drop to
    the other nodes, where lolor refuses it in the apply worker:

    ```sql
    SELECT lolor.migrate_to_native();
    BEGIN;
    SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
    DROP EXTENSION lolor;
    COMMIT;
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

## Security

`lo_import()` and `lo_export()` read and write files on the server host. As in
core Postgres, `EXECUTE` on them is revoked from `PUBLIC`; grant it
deliberately if a non-superuser needs server-side file access.

Versions 1.0 through 1.2.3 left these two functions executable by every
database user. Upgrading to 2.0.0 revokes the privilege; see the
[release notes](lolor_release_notes.md).

## Limitations

- Native Postgres large object functionality cannot be used while you are using the lolor extension.
- lolor does not support the following statements against objects held in lolor storage: `ALTER LARGE OBJECT`, `GRANT ON LARGE OBJECT`, `COMMENT ON LARGE OBJECT`, and `REVOKE ON LARGE OBJECT`. Owners, ACLs and comments set while an object was in native storage are preserved across migration in both directions.
- `lolor.enable()`, `lolor.disable()`, the migration functions, `CREATE EXTENSION lolor`, and dropping the extension while lolor is enabled, refuse while any other session is connected to the database, the same rule as `ALTER DATABASE ... RENAME`: a renamed function keeps its OID, so a session that already resolved the `lo_*` functions would otherwise keep calling the previous implementation, and the row movement cannot be made atomic for other backends either. The calling session must reconnect after `enable()` or `disable()`. They also refuse to run from anything but a client session, so replicated DDL cannot drive them from an apply worker. Only client sessions count: background workers such as replication apply workers do not call the `lo_*` functions by name. To count reliably, each of these operations takes an exclusive lock on the database first, so a new connection to it waits until the operation's transaction ends. In single-user mode they run without the session check. Where a connection that never uses large objects is always present, such as an HA manager's (Patroni keeps two), a superuser can set `lolor.allow_other_sessions = on` for the session that runs the operation. It skips only the count; the locks and the client-session requirement stay. Every call of a native or lolor large object function checks that the function is still the one in use, so a connected session that used large objects before the switch gets an error telling it to reconnect, rather than reading or writing the store that is no longer in use. The calls also take a lock that these operations take exclusively, so on the primary an operation waits for transactions that are using large objects, and calls made during it wait for it to finish. With the setting on, an idle transaction that used large objects makes the operation wait, and new large object calls queue behind it; set `lock_timeout` in the session that runs it to bound the wait. Without the setting, the operation refuses at once instead of waiting. It also refuses if, when it starts, a prepared transaction that used large objects is pending. A transaction that is prepared while the operation is already waiting keeps the lock, and the operation then waits until that transaction is committed or rolled back with `COMMIT PREPARED` or `ROLLBACK PREPARED`, or until `lock_timeout` ends the wait. A view, column default or `BEGIN ATOMIC` function body that calls a large object function keeps the function it was created with, and fails after a switch until it is re-created.
- The loaded library and the installed extension must be the same version for `lolor.enable()`, `lolor.disable()`, the migration functions, `lolor.check_orphans()`, `lolor.fix_orphans()` and dropping the extension. After installing new library files, run `ALTER EXTENSION lolor UPDATE` in each database before using them; until then they refuse and name both versions.
- Objects in lolor storage are rows in ordinary tables and so cannot participate in `pg_shdepend`. `DROP ROLE`, `DROP OWNED BY` and `REASSIGN OWNED BY` do not see them: a role that owns them or appears in their ACL can be dropped without a warning, and `REASSIGN OWNED` / `DROP OWNED` leave them untouched. Before dropping a role, run `REASSIGN OWNED BY` or `DROP OWNED BY` in each database that has lolor, then `DROP ROLE`. For the role that owns the extension use `REASSIGN OWNED BY`: `DROP OWNED BY` would remove the extension too, and is refused while any object remains in lolor storage. Afterwards run `lolor.check_orphans()` in each such database and repair anything it reports with `lolor.fix_orphans(new_owner)`; `lolor.migrate_to_native()` refuses while orphans exist.
- Dropping lolor is refused while `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` or `lolor.pg_largeobject_description` is in a spock replication set, a publication or a subscription on this node, or was synchronized to this node through a spock subscription, whichever way the drop is spelled. The drop itself would succeed; what breaks is replication afterwards, since the other side keeps sending rows for a table this node no longer has. Remove the tables from the replication set, publication or subscription first, then migrate the objects out and drop. The refusal is enforced when the tables are deleted, not only by the event trigger, so disabling event triggers does not get around it. A spock subscriber knows the tables as replicated only from their initial synchronization; a table added to a replication set later is not seen by the check on that node. The step-by-step order is in [Dropping the extension](#dropping-the-extension).
- Role OIDs come from a cluster-wide counter that wraps around, so a new role can receive a dropped role's OID and silently become the owner or grantee of that role's orphaned objects. This cannot be detected after the fact, which is another reason to run `lolor.check_orphans()` promptly after dropping roles.
- Large object migration is node-local. Native large objects live in `pg_catalog.pg_largeobject`, which is never replicated, so each node holds an independent set and `migrate_from_native()` migrates only the local node's objects; with spock installed, the migration DML runs in repair mode and is not replicated. Run the migration on every node that holds native large objects, connecting to each node directly. It refuses to run inside an apply worker, so sending it through DDL replication fails on every subscriber. Migrated objects keep their original native OIDs, which are not node-encoded: if different nodes hold different objects under the same OID, the nodes' lolor contents will diverge and later replicated changes to those objects can conflict. Newly created large objects are collision-free, since new OIDs are node-encoded via `lolor.node` and checked against existing rows. To make that hazard an error rather than silent divergence, collect the other nodes' OIDs with `lolor.native_lo_oids()` and pass them in: `SELECT lolor.migrate_from_native(peer_oids => ARRAY[...])` refuses when any of them collide. Migration does not copy objects between nodes: an object that existed natively on only one node is, after migration, in only that node's lolor tables, and a later replicated change to it finds no row on the other nodes. After migrating every node, compare `lolor.digest()` across nodes to confirm they converged.
- Install, update and remove lolor on each node separately. With Spock 5, automatic DDL replication (`spock.enable_ddl_replication`) sends `CREATE EXTENSION lolor`, `ALTER EXTENSION lolor UPDATE` and `DROP EXTENSION lolor` to the other nodes, where lolor refuses the create and the drop inside the apply worker; the other nodes record the failure in `spock.exception_log` while the node that ran the statement reports success. Turn the setting off in the session that runs these statements. Spock 6 keeps these statements on the node where they are issued.
