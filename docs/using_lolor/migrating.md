# Migrating Large Objects

LOLOR doesn't move existing large objects for you. This page describes how to
move native large objects (the large objects that Postgres itself stores in
the `pg_catalog.pg_largeobject` catalog) into LOLOR storage, how to move them
back to native storage before you remove LOLOR, and how to migrate large
objects into a cluster that already has Spock nodes.

## Native to LOLOR (Manual)

If your database already contains native Postgres large objects, call
`migrate_from_native()` after enabling the extension.  The migration preserves
original OIDs, owners, ACLs, and data, so existing application references remain
valid.

With Spock 5, turn off automatic DDL replication for `CREATE EXTENSION`;
otherwise Spock sends the statement to the other nodes, where LOLOR refuses
it in the apply worker:

```sql
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
CREATE EXTENSION lolor;
COMMIT;
SELECT lolor.migrate_from_native();
```

The function returns the number of large objects migrated.  It is safe to call
when there are no native large objects.  This step is intentionally not
automatic: it requires superuser privileges and should be performed during a
maintenance window.

## LOLOR to Native (Before DROP EXTENSION)

If you have upgraded to [LOLOR version 2.0.0](../upgrading.md), dropping the
extension never removes data unless a superuser sets
[`lolor.allow_unsafe_drop`](../install_configure/configuration_parameters.md#lolorallow_unsafe_drop).

In a replicated cluster, first take the LOLOR tables out of replication as
described in [Dropping the Extension](../drop_extension.md); the
drop is refused while they are still part of replication. Then move the
large objects back to native Postgres storage and drop the extension. With
Spock 5, turn off automatic DDL replication for the drop; otherwise Spock
sends it to the other nodes, where LOLOR refuses it in the apply worker:

```sql
SELECT lolor.migrate_to_native();
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
DROP EXTENSION lolor;
COMMIT;
```

Both paths preserve OIDs, owners, ACLs, comments and data, and copy pages
verbatim so sparse large objects stay sparse. Moving an object to native
storage also reinstates its `pg_shdepend` entries, so `DROP ROLE`, `REASSIGN
OWNED` and `DROP OWNED` continue to see it.

`migrate_to_native()` does not require LOLOR to be enabled; it operates on the
catalogs directly.

`migrate_from_native()` does not check whether LOLOR is enabled. If LOLOR is
disabled, the objects still move into LOLOR storage, and the native
`pg_catalog.lo_*` functions then report that they do not exist. No data is
lost; the objects are reachable again after `lolor.enable()`. Enable LOLOR
before migrating so that applications never see that state.

Security labels on large objects cannot be represented in LOLOR storage and
cannot be reinstated without their label provider, so `migrate_from_native()`
refuses rather than discarding them. Remove them first if you hit this.

A helper supports verifying a migration across nodes:

```sql
SELECT * FROM lolor.digest();         -- per-object checksum, compare across nodes
```

The drop is refused while any object remains in LOLOR storage, on every path
that reaches the extension (`DROP EXTENSION`, `DROP SCHEMA lolor CASCADE`,
`DROP OWNED BY`). It is also refused while `lolor.pg_largeobject` or
`lolor.pg_largeobject_description` still holds rows that belong to no object,
as happens after `lolor.pg_largeobject_metadata` is emptied by hand; delete
those rows first. The drop itself moves no data; an event trigger puts the
native `pg_catalog.lo_*` names back first, so a normal drop of an enabled LOLOR
works. An object access hook makes the same checks when the extension is
deleted, and also refuses if LOLOR is still enabled at that point, for example
because event triggers are turned off. To discard whatever
is in LOLOR storage instead, a superuser can set `lolor.allow_unsafe_drop = on`
for the session that runs the drop. It skips every check, but the drop still
puts the native function names back, and stops with the error if a rename
fails, so that it can be tried again. Other sessions may be connected during
such a drop; they must reconnect before they use large objects again. If the
`lo_on_drop_extension` event trigger is disabled, nothing is renamed and the
drop warns that the names are still parked.

If the rename keeps failing, something else holds a name the drop needs,
for example a `pg_catalog.lolor_<name>` function that is not LOLOR's own.
Either remove or rename whatever holds the name and run the drop again, or,
with `lolor.allow_unsafe_drop` still on for the session, disable the
`lo_on_drop_extension` event trigger, drop, and rename the
`pg_catalog.lo*_orig` functions back by hand, `loread_orig` and
`lowrite_orig` included; the drop warns in that case. Without the setting
the drop is refused while LOLOR is enabled.

While LOLOR is enabled, a normal drop renames the native functions back, so
it has the same requirements as `lolor.disable()`: no other session connected
to the database, and a client session. A disabled LOLOR renames nothing, and
the drop has no such requirement.

`lolor.enable()` and `lolor.disable()` refuse while
any other session is connected to the database, and refuse to run from
anything but a client session. Reconnect client sessions after `enable()` or
`disable()`: libpq caches the large object function OIDs per connection.
If a connection that does not use large objects is always present, such as
an HA manager's, a superuser can set `lolor.allow_other_sessions = on` for
the session that runs them; see [Limitations](../index.md#limitations).

Two helpers find and repair objects whose roles have been dropped:

```sql
SELECT * FROM lolor.check_orphans();  -- objects referring to a dropped role
SELECT lolor.fix_orphans('some_role');  -- reassign them and drop dead ACL entries
```

When the spock extension is installed, both migration functions run under
`spock.repair_mode()`, so the row-shuffling migration DML is **not** replicated
to other nodes.  This is essential for `migrate_to_native()`: its deletes from
the LOLOR tables would otherwise replicate while the native re-creation stayed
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

## Migrating in a Cluster That Already Has Several Nodes

This procedure is written for a cluster that replicates with Spock; step 1
uses `spock.wait_slot_confirm_lsn`.

Native large objects are never replicated, so before migration each node holds
only the objects that were created on that node. Migration moves those objects
into that node's LOLOR tables and does not replicate the rows. An object that
existed on one node is therefore still on only that node afterwards. LOLOR
replicates changes made from then on, so a later write to that object, or an
unlink of it, reaches the other nodes as a change to rows they do not have.

Native OIDs are not node-encoded. Each node assigns them from its own counter,
so two nodes can hold different objects under the same OID. Compare the
content of every object on every node before you migrate or copy anything.
The node that holds the most objects does not necessarily hold the right ones.

If the database has a single node, install LOLOR and migrate first, and add
the other nodes afterwards. The initial synchronization of a new node copies
the LOLOR tables, because they are in the replication set.

In a cluster that already has several nodes, use the following procedure:

1. Stop large object activity on every node, and keep it stopped until the
    last step succeeds. The migration functions refuse while any other
    client session is connected to the database, so also disconnect idle
    client sessions. Where a connection that never uses large objects is
    always present, such as an HA manager's, a superuser can set
    `lolor.allow_other_sessions = on` for the session that runs the
    migration; see [Limitations](../index.md#limitations). Then let
    replication catch up on each node:

    ```sql
    SELECT spock.wait_slot_confirm_lsn(NULL, pg_current_wal_insert_lsn());
    ```

2. On every node, list each object in both storages. The first half of the
    following query reads native storage and returns the same columns as
    `lolor.digest()`, which reads LOLOR storage. Each row shows the owner,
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

    - Every node that holds the OID shows the same row. Treat the rows as
      one object only when you know they are the same object, for example
      because one was copied from the other; otherwise treat the OID as in
      the last case.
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
    Leave out only the OIDs that step 3 confirmed as the same object on
    this node. The migration refuses if any of the OIDs you pass is a
    native object on this node. If no OID remains, pass `ARRAY[]::oid[]`:

    ```sql
    SELECT lolor.migrate_from_native(peer_oids => ARRAY[...]::oid[]);
    ```

    The call returns the number of objects it moved. It returns -1, and
    moves nothing, when it refuses to run because of a logical replication
    slot, such as a slot that does not use the `spock_output` plugin. Drop
    the blocking slots, or wait until their owner drops them, and run the
    call again until it succeeds on this node. Before you go on, confirm
    that the following query returns 0 on every node:

    ```sql
    SELECT count(*) FROM lolor.native_lo_oids();
    ```

6. Run `lolor.digest()` on every node and compare the output. Every OID that
    two nodes hold must show the same row; if one doesn't, stop and resolve
    it as in step 3. Before you copy rows between nodes, also run the role
    checks described in
    [Adding a Node to a Cluster That Uses LOLOR](adding_a_node.md).
    Those checks confirm that each role OID names the same role on the
    source node and on each node that receives the copy.

7. Copy the objects that only some nodes hold. If one node now holds every
    object, resynchronize the LOLOR tables on each other node from that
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
    three LOLOR tables, without deleting or overwriting any row. With ACE,
    run `table-diff` and then `table-repair --bidirectional` on each table.
    A repair from one source of truth would delete the objects that only
    the other nodes hold. If the diff shows a row that differs between
    nodes, stop and resolve it by hand.

8. Run `lolor.digest()` on every node and compare the output; it must match
    on every node. Matching output shows that the nodes agree now, not that
    later changes will replicate. Before the applications resume, run the
    following on every node. Each of the three LOLOR tables must show
    `default` in the `set_name` column. Every subscription must show the
    status `replicating` and list `default` in `replication_sets`:

    ```sql
    SELECT relname, set_name FROM spock.tables WHERE nspname = 'lolor';
    SELECT subscription_name, status, replication_sets
      FROM spock.sub_show_status();
    ```

    A subscription without `default` still reports `replicating`, but it
    doesn't carry the LOLOR tables. If a table shows no set, add it as shown
    in [Configuring LOLOR for Replication](../install_configure/index.md#configuring-lolor-for-replication). If a
    subscription lacks `default`, add the set on that subscription's node;
    on n2 the subscription to n1 is `sub_n1_n2`:

    ```sql
    SELECT spock.sub_add_repset('sub_n1_n2', 'default');
    ```

    Don't resume large object activity until every subscription on every
    node includes `default`. Then let the applications use large objects
    again.

`lolor.digest()` reports each object's owner, ACL and comment, and a hash of
its pages that includes each page number. Matching output means the LOLOR
tables hold the same objects.
