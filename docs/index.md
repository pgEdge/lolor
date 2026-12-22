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


## Security Considerations

Review the following security considerations before you use LOLOR:

- `lo_import()` and `lo_export()` read and write files on the server host. As
  in core Postgres, `EXECUTE` on these functions is revoked from `PUBLIC`;
  grant it deliberately if a non-superuser needs server-side file access.
  LOLOR versions 1.0 through 1.2.3 left these two functions executable by
  every database user. Upgrading to LOLOR version 2.0.0 revokes the
  privilege; see the [LOLOR Release Notes](lolor_release_notes.md).
- In LOLOR versions earlier than 2.0.0, `DROP EXTENSION lolor` silently
  discards every object in LOLOR storage. LOLOR version 2.0.0 refuses to drop
  the extension while any object remains in LOLOR storage, unless a superuser
  sets
  [`lolor.allow_unsafe_drop`](install_configure/configuration_parameters.md#lolorallow_unsafe_drop).
  To protect your large objects, [upgrade to version 2.0.0](upgrading.md). For
  the conditions that block a drop, see
  [Dropping the Extension](drop_extension.md).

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
- Dropping LOLOR is refused while `lolor.pg_largeobject`, `lolor.pg_largeobject_metadata` or `lolor.pg_largeobject_description` is in a spock replication set, a publication or a subscription on this node, or was synchronized to this node through a spock subscription, whichever way the drop is spelled. The drop itself would succeed; what breaks is replication afterwards, since the other side keeps sending rows for a table this node no longer has. Remove the tables from the replication set, publication or subscription first, then migrate the objects out and drop. The refusal is enforced when the tables are deleted, not only by the event trigger, so disabling event triggers does not get around it. A spock subscriber knows the tables as replicated only from their initial synchronization; a table added to a replication set later is not seen by the check on that node. The step-by-step order is in [Dropping the extension](drop_extension.md).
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

