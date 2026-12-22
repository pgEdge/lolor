# LOLOR - Managing Large Objects for Logical Replication

[LOLOR](https://github.com/pgEdge/lolor) is an extension that makes Postgres-style large objects compatible with logical Replication.

Postgres supports large objects as related chunks as described in the [pg_largeobject](https://www.postgresql.org/docs/current/catalog-pg-largeobject.html) table. Large objects provide stream-style access to user data stored in a special large-object structure in the catalog. Large objects stored in catalog tables require special handling during replication; the LOLOR extension allows for the storage of large objects in non-catalog tables, aiding in replication of large objects.

LOLOR creates and manages large object related tables in the `lolor` schema:

```
lolor.pg_largeobject
lolor.pg_largeobject_metadata
```

Postgres large objects allow you to store large files within the database. Each large object is recognised by an OID that is assigned at the time of its creation. LOLOR stores objects in smaller segments within a separate system table and generates associated OIDs for large objects that are distinct from those of native large objects.

Use of the `lolor` extension requires Postgres 16 or newer.


## Dropping the Extension

You don't need to drop the extension to stop using LOLOR for a while.
`lolor.disable()` switches the large object functions back to native storage,
and the objects in LOLOR storage stay where they are until you run
`lolor.enable()` again; see [LOLOR Functions](using_lolor/functions.md). Drop
the extension only if you are removing LOLOR permanently.

In a replicated cluster, the LOLOR tables are published, subscribed to, or
both. LOLOR refuses to drop the extension while any of the tables is still
part of replication. The drop itself would succeed, but the other nodes would
keep sending or expecting rows for tables that this node no longer has.

!!! hint

    Disabling a subscription isn't enough; the check looks at which
    replication sets, publications, and subscriptions include the tables, not
    at whether replication is running.

Take the tables out of replication before you drop the extension. The
procedure takes the LOLOR tables out of replication on every node, so it
removes LOLOR from the whole cluster. You can't drop LOLOR from one node while
that node stays in the cluster; the other nodes would keep sending it changes
to the LOLOR tables.

With Spock, the other tables keep replicating. The exception is any table
that step 1 lists; changes to a listed table don't replicate between steps 2
and 3. If you're using native logical replication, step 4 drops the
subscriptions that point at the node; replication of their other tables
stops until you create and enable the subscriptions again.

Plan a maintenance window. Both the migration and the drop refuse to run
while any other client session is connected to the database, so you have to
stop the applications anyway. The examples use `mypub` for a
publication, `mysub` for a subscription, and `public.t1` for a table that
step 1 lists; replace them with your own names. Then work in this order:

1. Disconnect every application from the database on every node. From here
    until every node has finished, make no large object changes on any node,
    from an administrator's session either. Once the tables leave
    replication, a change made on one node no longer reaches the others. The
    nodes would then migrate different data.

    Wait for replication to catch up. With Spock, run the following command
    on every node; it returns when every subscriber has confirmed the changes
    made so far:

    ```sql
    SELECT spock.wait_slot_confirm_lsn(NULL, NULL);
    ```

    With native logical replication, run the following command once on each
    publisher; it records the current WAL position in a psql variable:

    ```sql
    SELECT pg_current_wal_lsn() AS target \gset
    ```

    Then run the following query in the same psql session, and repeat it
    until every row shows `t`:

    ```sql
    SELECT slot_name, active, confirmed_flush_lsn >= :'target' AS caught_up
      FROM pg_replication_slots
     WHERE slot_type = 'logical' AND database = current_database();
    ```

    The query checks the slot of every subscription, whether or not its
    subscriber is connected. A row that shows `f` in the `active` column
    belongs to a subscriber that isn't connected. Reconnect that subscriber
    and let it catch up before you continue; dropping its slot later would
    discard the changes that it hasn't received.

    Then confirm that the nodes agree:

    ```sql
    SELECT * FROM lolor.digest();   -- run on every node; the output must match
    ```

    With Spock, also list the tables that step 3 would copy again. Run the
    following query on every node:

    ```sql
    SELECT s.sub_name, t.set_name, t.nspname, t.relname,
           rt.set_att_list AS columns,
           pg_get_expr(rt.set_row_filter, rt.set_reloid) AS row_filter
      FROM spock.subscription s
      JOIN spock.tables t ON t.set_name = ANY (s.sub_replication_sets)
      JOIN spock.replication_set rs ON rs.set_name = t.set_name
      JOIN spock.local_node n ON n.node_id = rs.set_nodeid
      JOIN spock.replication_set_table rt
        ON rt.set_id = rs.set_id AND rt.set_reloid = t.relid
     WHERE t.nspname <> 'lolor'
       AND NOT EXISTS (SELECT 1 FROM spock.local_sync_status l
                        WHERE l.sync_subid = s.sub_id
                          AND l.sync_nspname = t.nspname
                          AND l.sync_relname = t.relname)
     ORDER BY 1, 2, 3, 4;
    ```

    The query lists each table in a replication set that a subscription has
    no synchronization record for. With automatic DDL replication, that
    includes every table created after the subscription. The `columns` and
    `row_filter` columns show the table's column list and row filter in the
    set; record them, because step 3 restores them. The query reads
    this node's replication sets, so it assumes that every node's sets hold
    the same tables. Steps 2 and 3 take the listed tables out of the
    replication sets and add them back; if the query lists nothing, skip
    those parts.

2. Stop publishing the tables. With Spock, remove them from the replication
    set on every node:

    ```sql
    SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject');
    SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject_metadata');
    SELECT spock.repset_remove_table('default', 'lolor.pg_largeobject_description');
    ```

    On every node, also remove each table that step 1 listed from the
    replication set that the query named:

    ```sql
    SELECT spock.repset_remove_table('default', 'public.t1');
    ```

    With native logical replication, drop the LOLOR tables from the
    publication instead:

    ```sql
    ALTER PUBLICATION mypub DROP TABLE lolor.pg_largeobject, lolor.pg_largeobject_metadata,
        lolor.pg_largeobject_description;
    ```

    A publication created `FOR TABLES IN SCHEMA lolor` drops them with
    `ALTER PUBLICATION mypub DROP TABLES IN SCHEMA lolor`. A `FOR ALL
    TABLES` publication publishes them for as long as it exists; drop it,
    or recreate it with an explicit table list.

3. Stop subscribing to the tables. A node that synchronized the tables when
    its Spock subscription was created still counts them as replicated.
    Refresh each subscription so that it forgets tables that are no longer
    in the provider's replication sets.

    !!! warning

        `spock.sub_alter_sync()` also copies data. It starts a copy of every
        table in the provider's replication sets that has no synchronization
        record for the subscription. The copy fails on duplicate keys, and
        that table stops replicating to the node. Run the function only
        after step 2 has removed every table that step 1 listed, on every
        node.

    Run the following command for every subscription on every node:

    ```sql
    SELECT spock.sub_alter_sync('mysub');
    ```

    After the command has run for every subscription on every node, add
    each table that step 1 listed back to its replication set, on every
    node. Pass the `columns` and `row_filter` values that step 1 recorded
    for the table, and leave out an argument whose value was empty. Without
    them, the table replicates all of its columns and rows. For example, the
    following command restores a column list and a row filter:

    ```sql
    SELECT spock.repset_add_table('default', 'public.t1',
        columns := '{id,v}', row_filter := '(id > 0)');
    ```

    Run the step 1 query again on every node; it must list the same tables,
    column lists, and row filters as before. A change made to one of these
    tables between steps 2 and 3 never reaches the other nodes. Make sure
    that nothing writes to them in between.

    With native logical replication, refresh the subscription on each
    subscriber:

    ```sql
    ALTER SUBSCRIPTION mysub REFRESH PUBLICATION;
    ```

    From here no node publishes the tables and no subscription expects
    changes for them, so the order in which the nodes finish the last step
    does not matter.

4. On each node, connecting to it directly as the only client session,
    migrate the data out and drop the extension. With Spock, the migration
    runs in repair mode and is not replicated. With Spock 5, also turn off
    automatic DDL replication for the drop. Otherwise Spock sends the drop to
    the other nodes, where LOLOR refuses it in the apply worker:

    ```sql
    SELECT lolor.migrate_to_native();
    BEGIN;
    SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
    DROP EXTENSION lolor;
    COMMIT;
    ```

    The migration refuses while a logical replication slot of any plugin
    other than Spock's exists in the database. A native subscription keeps
    its slot on the publisher even when refreshed or disabled. Before you
    migrate on a node, drop each native subscription that points at the
    node. First save the subscription's publications and options, so that
    you can create it again with the same settings; run the following query
    on the subscriber as a superuser:

    ```sql
    SELECT * FROM pg_subscription WHERE subname = 'mysub';
    ```

    Then run the following command on the subscriber:

    ```sql
    DROP SUBSCRIPTION mysub;
    ```

    Dropping the subscription also removes its slot. Don't drop a
    subscription's slot by hand; the subscription then fails to connect.

    Keep the applications disconnected until every node has finished and
    the subscriptions exist again. Create each subscription again with its
    saved connection string (`subconninfo`) and publications
    (`subpublications`). Repeat each option whose saved value differs from
    the default, such as `origin` (`suborigin`), `binary` (`subbinary`), and
    `streaming` (`substream`). Also set `copy_data = false`, because the
    subscriber already holds the data; the default copy would fail on a
    duplicate key or add the rows twice. Set `enabled = false` as well, so
    that replication doesn't resume before the repair that follows. For a
    subscription that was created with `origin = none`, run the following
    command on the subscriber:

    ```sql
    CREATE SUBSCRIPTION mysub
        CONNECTION 'host=n1.example.com dbname=app user=replicator'
        PUBLICATION mypub
        WITH (copy_data = false, enabled = false, origin = none);
    ```

    A change made to a published table while its subscription was gone does
    not reach the subscriber; bring the rows that changed back in line by
    hand. Changes made after you create the subscription wait in its slot.
    Then start replication; run the following command on the subscriber:

    ```sql
    ALTER SUBSCRIPTION mysub ENABLE;
    ```

    Where a connection that never uses large objects is always present,
    such as an HA manager's, a superuser can set
    `lolor.allow_other_sessions = on` in the session that runs these
    statements; see [Limitations](#limitations).

Without replication, there is a single node. Disconnect the applications,
then run `lolor.migrate_to_native()` and `DROP EXTENSION lolor` as the only
client session.

## Security Considerations

`lo_import()` and `lo_export()` read and write files on the server host. As in
core Postgres, `EXECUTE` on these functions is revoked from `PUBLIC`; grant it
deliberately if a non-superuser needs server-side file access.

Versions 1.0 through 1.2.3 left these two functions executable by every
database user. Upgrading to 2.0.0 revokes the privilege; see the
[release notes](lolor_release_notes.md).

## Limitations

- Native Postgres large object functionality cannot be used while you are using the LOLOR extension.
- LOLOR does not support the following statements against objects held in LOLOR storage: `ALTER LARGE OBJECT`, `GRANT ON LARGE OBJECT`, `COMMENT ON LARGE OBJECT`, and `REVOKE ON LARGE OBJECT`. Owners, ACLs and comments set while an object was in native storage are preserved across migration in both directions.
- The following operations switch the large object functions between native
  and LOLOR storage: `lolor.enable()`, `lolor.disable()`,
  `lolor.migrate_from_native()`, `lolor.migrate_to_native()`,
  `CREATE EXTENSION lolor`, and `DROP EXTENSION lolor` while LOLOR is
  enabled. These operations follow these rules:

    - Each operation refuses while any other client session is connected to
      the database, as `ALTER DATABASE ... RENAME` does. A renamed function
      keeps its OID, so a connected session could keep calling the old
      implementation; the row movement also can't be atomic for other
      sessions.
    - Only client sessions count; background workers, such as replication
      apply workers, don't call the `lo_*` functions by name.
    - Each operation first takes an exclusive lock on the database, so a new
      connection waits until the operation's transaction ends.
    - Each operation runs only from a client session, so replicated DDL
      can't run it from an apply worker.
    - In single-user mode, the operations skip the session check.
    - After `enable()` or `disable()`, reconnect the session that ran it.

- If a connection that never uses large objects must stay connected (such as
  the two connections that Patroni, an HA manager, keeps open), a superuser
  can set `lolor.allow_other_sessions = on` in the session that runs the
  operation. The setting skips only the check for other sessions; the locks
  and the client-session requirement still apply. With the setting on, the
  operation waits for any idle transaction that used large objects, and new
  large object calls wait until the operation finishes. Set `lock_timeout` in
  the same session to limit the wait. With the setting off, the operation
  refuses at once instead of waiting.
- Every call to a native or LOLOR large object function checks that the
  function is still the one in use. A session that used large objects before
  a switch gets an error telling it to reconnect, instead of reading or
  writing the store that is no longer in use. These calls also take a lock
  that the operations take exclusively. On the primary, with
  `lolor.allow_other_sessions` on, an operation waits for transactions that
  are using large objects; with the setting off, the operation fails at once
  while such a transaction is open. Calls made during the operation wait for
  it to finish.
- An operation refuses if, when it starts, a prepared transaction that used
  large objects is pending. A transaction that is prepared while the
  operation is already waiting keeps its lock; the operation then waits until
  `COMMIT PREPARED` or `ROLLBACK PREPARED` ends that transaction, or until
  `lock_timeout` ends the wait.
- A view, column default, or `BEGIN ATOMIC` function body that calls a large
  object function keeps the function it was created with. After a switch,
  the object fails until you re-create it.
- The loaded library and the installed extension must be the same version for `lolor.enable()`, `lolor.disable()`, the migration functions, `lolor.check_orphans()`, `lolor.fix_orphans()` and dropping the extension. After installing new library files, run `ALTER EXTENSION lolor UPDATE` in each database before using them; until then they refuse and name both versions.
- Objects in LOLOR storage are rows in ordinary tables and so cannot
  participate in `pg_shdepend`. `DROP ROLE`, `DROP OWNED BY` and
  `REASSIGN OWNED BY` don't see them. There is no way to move LOLOR objects
  off a role before you drop the role. `REASSIGN OWNED` and `DROP OWNED`
  leave them untouched, and `ALTER LARGE OBJECT ... OWNER TO` fails with
  `large object N does not exist`. `DROP ROLE` succeeds without a warning
  for a role that owns LOLOR objects or appears in their ACL. Before
  dropping a role, run `REASSIGN OWNED BY` or `DROP OWNED BY` in each
  database for the role's other objects, then `DROP ROLE`. For the role
  that owns the extension use `REASSIGN OWNED BY`; `DROP OWNED BY` would
  remove the extension too, and is refused while any object remains in
  LOLOR storage. After you drop the role, run `lolor.check_orphans()` and
  then `lolor.fix_orphans(new_owner)` in each database that has LOLOR; see
  [LOLOR Functions](using_lolor/functions.md#lolorcheck_orphans).
  `lolor.migrate_to_native()` refuses while orphans exist.
- Dropping LOLOR is refused while `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` or `lolor.pg_largeobject_description` is in a spock replication set, a publication or a subscription on this node, or was synchronized to this node through a spock subscription, whichever way the drop is spelled. The drop itself would succeed; what breaks is replication afterwards, since the other side keeps sending rows for a table this node no longer has. Remove the tables from the replication set, publication or subscription first, then migrate the objects out and drop. The refusal is enforced when the tables are deleted, not only by the event trigger, so disabling event triggers does not get around it. A spock subscriber knows the tables as replicated only from their initial synchronization; a table added to a replication set later is not seen by the check on that node. The step-by-step order is in [Dropping the extension](#dropping-the-extension).
- Role OIDs come from a cluster-wide counter that wraps around, so a new role can receive a dropped role's OID and silently become the owner or grantee of that role's orphaned objects. This cannot be detected after the fact, which is another reason to run `lolor.check_orphans()` promptly after dropping roles.
- Large object migration is node-local. Native large objects live in `pg_catalog.pg_largeobject`, which is never replicated, so each node holds an independent set and `migrate_from_native()` migrates only the local node's objects; with spock installed, the migration DML runs in repair mode and is not replicated. Run the migration on every node that holds native large objects, connecting to each node directly. It refuses to run inside an apply worker, so sending it through DDL replication fails on every subscriber. Migrated objects keep their original native OIDs, which are not node-encoded: if different nodes hold different objects under the same OID, the nodes' LOLOR contents will diverge and later replicated changes to those objects can conflict. Newly created large objects are collision-free when LOLOR assigns the OID, since those OIDs are node-encoded via `lolor.node` and checked against existing rows; an OID passed explicitly is used as given (see [Using LOLOR](using_lolor/index.md)). To make that hazard an error rather than silent divergence, collect the other nodes' OIDs with `lolor.native_lo_oids()` and pass them in: `SELECT lolor.migrate_from_native(peer_oids => ARRAY[...])` refuses when any of them collide. Migration does not copy objects between nodes: an object that existed natively on only one node is, after migration, in only that node's LOLOR tables, and a later replicated change to it finds no row on the other nodes. After migrating every node, compare `lolor.digest()` across nodes to confirm they converged, and keep large object activity stopped on every node until the output matches on all of them; the full procedure is in [Migrating in a Cluster That Already Has Several Nodes](using_lolor/migrating.md#migrating-in-a-cluster-that-already-has-several-nodes).
- Install, update, and remove LOLOR on each node separately. Spock handles
  these statements differently on each Spock version:

    - With Spock 5, automatic DDL replication (`spock.enable_ddl_replication`)
      sends `CREATE EXTENSION lolor`, `ALTER EXTENSION lolor UPDATE`, and
      `DROP EXTENSION lolor` to the other nodes. LOLOR refuses the create and
      the drop in the apply worker on those nodes, which record the failure
      in `spock.exception_log`; the node that ran the statement reports
      success. Turn the setting off in the session that runs these
      statements.
    - With Spock 6, these statements stay on the node where you run them.

