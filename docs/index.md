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

In a replicated cluster, the LOLOR tables are published, subscribed to, or
both. LOLOR refuses to drop the extension while any of the tables is still
part of replication. The drop itself would succeed, but the other nodes would
keep sending or expecting rows for tables that this node no longer has.
Disabling a subscription isn't enough; the check looks at which replication
sets, publications, and subscriptions include the tables, not at whether
replication is running. Instead, take the tables out of replication before
you drop the extension. With Spock, every other table continues to
replicate. With native logical replication, step 4 drops the subscriptions
that point at the node; replication of their other tables stops until you
create the subscriptions again.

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
    the other nodes, where LOLOR refuses it in the apply worker:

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

- Native Postgres large object functionality cannot be used while you are using the LOLOR extension.
- LOLOR does not support the following statements against objects held in LOLOR storage: `ALTER LARGE OBJECT`, `GRANT ON LARGE OBJECT`, `COMMENT ON LARGE OBJECT`, and `REVOKE ON LARGE OBJECT`. Owners, ACLs and comments set while an object was in native storage are preserved across migration in both directions.
- `lolor.enable()`, `lolor.disable()`, the migration functions, `CREATE EXTENSION lolor`, and dropping the extension while LOLOR is enabled, refuse while any other session is connected to the database, the same rule as `ALTER DATABASE ... RENAME`: a renamed function keeps its OID, so a session that already resolved the `lo_*` functions would otherwise keep calling the previous implementation, and the row movement cannot be made atomic for other backends either. The calling session must reconnect after `enable()` or `disable()`. They also refuse to run from anything but a client session, so replicated DDL cannot drive them from an apply worker. Only client sessions count: background workers such as replication apply workers do not call the `lo_*` functions by name. To count reliably, each of these operations takes an exclusive lock on the database first, so a new connection to it waits until the operation's transaction ends. In single-user mode they run without the session check. Where a connection that never uses large objects is always present, such as an HA manager's (Patroni keeps two), a superuser can set `lolor.allow_other_sessions = on` for the session that runs the operation. It skips only the count; the locks and the client-session requirement stay. Every call of a native or LOLOR large object function checks that the function is still the one in use, so a connected session that used large objects before the switch gets an error telling it to reconnect, rather than reading or writing the store that is no longer in use. The calls also take a lock that these operations take exclusively, so on the primary an operation waits for transactions that are using large objects, and calls made during it wait for it to finish. With the setting on, an idle transaction that used large objects makes the operation wait, and new large object calls queue behind it; set `lock_timeout` in the session that runs it to bound the wait. Without the setting, the operation refuses at once instead of waiting. It also refuses if, when it starts, a prepared transaction that used large objects is pending. A transaction that is prepared while the operation is already waiting keeps the lock, and the operation then waits until that transaction is committed or rolled back with `COMMIT PREPARED` or `ROLLBACK PREPARED`, or until `lock_timeout` ends the wait. A view, column default or `BEGIN ATOMIC` function body that calls a large object function keeps the function it was created with, and fails after a switch until it is re-created.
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
  [LOLOR Functions](functions.md#lolorcheck_orphans).
  `lolor.migrate_to_native()` refuses while orphans exist.
- Dropping LOLOR is refused while `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` or `lolor.pg_largeobject_description` is in a spock replication set, a publication or a subscription on this node, or was synchronized to this node through a spock subscription, whichever way the drop is spelled. The drop itself would succeed; what breaks is replication afterwards, since the other side keeps sending rows for a table this node no longer has. Remove the tables from the replication set, publication or subscription first, then migrate the objects out and drop. The refusal is enforced when the tables are deleted, not only by the event trigger, so disabling event triggers does not get around it. A spock subscriber knows the tables as replicated only from their initial synchronization; a table added to a replication set later is not seen by the check on that node. The step-by-step order is in [Dropping the extension](#dropping-the-extension).
- Role OIDs come from a cluster-wide counter that wraps around, so a new role can receive a dropped role's OID and silently become the owner or grantee of that role's orphaned objects. This cannot be detected after the fact, which is another reason to run `lolor.check_orphans()` promptly after dropping roles.
- Large object migration is node-local. Native large objects live in `pg_catalog.pg_largeobject`, which is never replicated, so each node holds an independent set and `migrate_from_native()` migrates only the local node's objects; with spock installed, the migration DML runs in repair mode and is not replicated. Run the migration on every node that holds native large objects, connecting to each node directly. It refuses to run inside an apply worker, so sending it through DDL replication fails on every subscriber. Migrated objects keep their original native OIDs, which are not node-encoded: if different nodes hold different objects under the same OID, the nodes' LOLOR contents will diverge and later replicated changes to those objects can conflict. Newly created large objects are collision-free when LOLOR assigns the OID, since those OIDs are node-encoded via `lolor.node` and checked against existing rows; an OID passed explicitly is used as given (see [Using LOLOR](using_lolor.md)). To make that hazard an error rather than silent divergence, collect the other nodes' OIDs with `lolor.native_lo_oids()` and pass them in: `SELECT lolor.migrate_from_native(peer_oids => ARRAY[...])` refuses when any of them collide. Migration does not copy objects between nodes: an object that existed natively on only one node is, after migration, in only that node's LOLOR tables, and a later replicated change to it finds no row on the other nodes. After migrating every node, compare `lolor.digest()` across nodes to confirm they converged, and keep large object activity stopped on every node until the output matches on all of them; the full procedure is in [Migrating in a Cluster That Already Has Several Nodes](migrating.md#migrating-in-a-cluster-that-already-has-several-nodes).
- Install, update and remove LOLOR on each node separately. With Spock 5, automatic DDL replication (`spock.enable_ddl_replication`) sends `CREATE EXTENSION lolor`, `ALTER EXTENSION lolor UPDATE` and `DROP EXTENSION lolor` to the other nodes, where LOLOR refuses the create and the drop inside the apply worker; the other nodes record the failure in `spock.exception_log` while the node that ran the statement reports success. Turn the setting off in the session that runs these statements. Spock 6 keeps these statements on the node where they are issued.
