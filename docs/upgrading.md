# Upgrading to LOLOR 2.0.0

This page describes how to upgrade LOLOR from an earlier version.

Unlike earlier versions, which dropped the LOLOR tables and silently discarded
every object in them, LOLOR version 2.0.0 protects your large objects when the
extension is dropped. LOLOR version 2.0.0 refuses to drop the extension while
any object remains in LOLOR storage or while the LOLOR tables are part of
replication, unless a superuser sets
[`lolor.allow_unsafe_drop`](install_configure/configuration_parameters.md#lolorallow_unsafe_drop).
It also refuses to drop the extension while other client sessions are
connected, unless a superuser sets
[`lolor.allow_other_sessions`](install_configure/configuration_parameters.md#lolorallow_other_sessions).
For the full list of changes, see the
[LOLOR Release Notes](lolor_release_notes.md).

You must be a superuser to perform an upgrade. During the upgrade process, you
will be required to perform a server restart on each node. Complete steps 1
through 4 on every node, connecting to each node directly for the SQL steps.
Start step 5 only after every node has finished step 4, and wait until each
node has completed step 5 before migrating large objects:

1. Install the new LOLOR package or library files on the server and on each
   of its physical standbys.
2. Add `lolor` to `shared_preload_libraries` in `postgresql.conf` on the
   server and on each standby.
3. Restart the server and each standby.
4. Update the extension as a superuser in every database that has LOLOR.
   With Spock 5, turn off automatic DDL replication for the update;
   otherwise Spock sends the update to the other nodes, where it fails on
   any node that does not yet preload the 2.0.0 library and is recorded in
   `spock.exception_log`. `SET LOCAL` keeps the setting off only until the
   transaction ends, so later DDL in the same session is replicated again:

    ```sql
    BEGIN;
    SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
    ALTER EXTENSION lolor UPDATE;
    COMMIT;
    ```

5. If the LOLOR tables are replicated, add the new comment table wherever
   the other LOLOR tables are replicated. Skip this step on a database that
   does not replicate them. With Spock, add it to the replication set that
   holds the other LOLOR tables:

    ```sql
    SELECT spock.repset_add_table('default',
                                  'lolor.pg_largeobject_description');
    ```

    With a native publication that lists the LOLOR tables, add it to the
    publication, then refresh each subscription to it on the subscribers:

    ```sql
    ALTER PUBLICATION mypub ADD TABLE lolor.pg_largeobject_description;
    -- on each subscriber:
    ALTER SUBSCRIPTION mysub REFRESH PUBLICATION;
    ```

    A publication created `FOR ALL TABLES` or `FOR TABLES IN SCHEMA lolor`
    includes the new table already; refresh its subscriptions.

    A node still on 1.2.3 has no comment table, so a change to the table
    that is replicated to it fails there, and Spock's default
    `spock.exception_behaviour` of `transdiscard` then discards the whole
    transaction on that node.

Between step 1 and step 3, a new session that uses a large object fails
because the new library refuses to load on demand. A server that preloads
the old library does not have that window; new sessions keep using the
preloaded 1.2.3 library until the restart. To upgrade that way, perform
step 2 and a restart first, while the 1.2.3 files are still installed, and
then continue with steps 1, 3, 4 and 5. This order costs a second restart.

Review the following changes in behavior before you upgrade:

- LOLOR refuses to load on demand. `CREATE EXTENSION lolor`, `LOAD 'lolor'`
  and any call that reaches a LOLOR function fail with
  `lolor must be loaded via "shared_preload_libraries"` unless the library
  is preloaded. Between step 1 and step 3, a new session that uses a large
  object receives that error unless the old library is already preloaded.
  The native
  `pg_catalog.lo_*` functions are not affected while LOLOR is not installed
  or is disabled.
- A missing or broken library now fails at server start instead of at the
  first `lo_open()` call.
- The update script revokes `EXECUTE` on `lo_import()` and `lo_export()`
  from `PUBLIC`. Grant the privilege to each role that needs server-side
  file access.
- The update script removes stale `pg_shdepend` rows for the current
  database only. Until every database that has LOLOR is updated, `DROP
  ROLE` keeps failing for a role that created large objects in a database
  that is not yet updated.
- Until step 4 is complete in a database, a drop of the extension is
  refused in that database, and the new functions do not exist there yet.
  From 2.0.0 on, `lolor.enable()`, `lolor.disable()`, the migration
  functions, `lolor.check_orphans()`, `lolor.fix_orphans()` and the drop
  require the loaded library and the installed extension to be the same
  version.
- `CREATE EXTENSION lolor`, `lolor.enable()`, `lolor.disable()`, the
  migration functions and a drop of an enabled LOLOR require that no other
  client session is connected to the database, unless a superuser sets
  [`lolor.allow_other_sessions`](install_configure/configuration_parameters.md#lolorallow_other_sessions).
  They also refuse to run
  from anything but a client session, so run them on each node directly
  and do not send them through DDL replication.
- Spock 5 automatic DDL replication sends `CREATE EXTENSION lolor`, `ALTER
  EXTENSION lolor UPDATE` and `DROP EXTENSION lolor` to the other nodes,
  where LOLOR refuses the create and the drop, and the update fails on a
  node that does not preload the 2.0.0 library. Turn off
  `spock.enable_ddl_replication` in the session that runs these
  statements. Spock 6 keeps these statements on the node where they are
  issued.
- `lolor.node` no longer accepts 16; the valid node ids are 1 through 15,
  and 0 means unset. A server configured with `lolor.node = 16` still
  starts, but the setting is rejected and falls back to 0, and every call
  that creates a large object then fails with
  `value for lolor.node is not set`. `ALTER EXTENSION lolor UPDATE`
  refuses to run while a configuration file or a per-database or per-role
  setting names a value above 15, and reports where the value is set.
  Change the setting on such a node to an unused value in the range 1
  through 15.
- `pg_upgrade` requires `lolor` in `shared_preload_libraries` on both the
  old cluster and the new cluster.
- The update script raises a notice when streaming replicas are attached,
  as a reminder that each replica needs LOLOR installed.

A database that ran `DROP EXTENSION lolor` on an earlier version keeps its
stale `pg_shdepend` rows, and no update script runs there. As a superuser in
that database, use the following query to find the stale class OIDs:

```sql
SELECT DISTINCT classid
  FROM pg_shdepend
 WHERE dbid = (SELECT oid FROM pg_database
                WHERE datname = current_database())
   AND classid NOT IN (SELECT oid FROM pg_class);
```

Then use the following command to remove the rows, substituting the
database OID and the class OIDs that the query returned:

```sql
DELETE FROM pg_shdepend
 WHERE dbid = <dbid> AND classid IN (<class OIDs>);
```
