# Dropping the Extension

You don't need to drop the extension if you're not using LOLOR functionality;
drop the extension only if you are removing LOLOR permanently. You can use
`lolor.disable()` to switch the large object functions back to native storage;
the objects in LOLOR storage stay where they are until you run
`lolor.enable()` again. For more information, see
[LOLOR Functions](using_lolor/functions.md).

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

2. Stop publishing the tables. With Spock, remove them from every
    replication set that contains them, on every node. The following query
    lists each replication set that contains a LOLOR table on the node:

    ```sql
    SELECT set_name, relname FROM spock.tables
     WHERE nspname = 'lolor' AND set_name IS NOT NULL;
    ```

    Remove each listed table from each listed set. The tables are usually in
    the `default` set only; in that case, run the following commands:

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
    node. First save the subscription's owner, publications, and options, so
    that you can create it again with the same settings; run the following
    query on the subscriber as a superuser:

    ```sql
    SELECT subowner::regrole AS owner, * FROM pg_subscription
     WHERE subname = 'mysub';
    ```

    Then run the following command on the subscriber:

    ```sql
    DROP SUBSCRIPTION mysub;
    ```

    Dropping the subscription also removes its slot, but no other slot. Don't
    drop a subscription's slot by hand; the subscription then fails to connect.
    Before you migrate, drop any other logical slot in this database, or wait
    for its owner to drop it. Check with the slot's owner first; dropping a
    slot removes its consumer's replication position, so a tool such as a
    change data capture pipeline misses later changes until it resynchronizes.
    If Spock is installed in the database, leave slots that use the
    `spock_output` plugin in place; on PostgreSQL 16.4 and later they don't
    block the migration. On PostgreSQL 16.0 through 16.3, every logical slot in
    the cluster blocks the migration, including Spock's; update to PostgreSQL
    16.4 or later before you migrate. On PostgreSQL 16.4 and later, the
    following query lists the slots in this database that block the migration:

    ```sql
    SELECT slot_name, plugin FROM pg_replication_slots
     WHERE slot_type = 'logical' AND database = current_database()
       AND plugin <> 'spock_output';
    ```

    Keep the applications disconnected until every node has finished and the
    subscriptions exist again. Make no change to the affected published tables
    from the time you drop a subscription until you enable it again. Create
    each subscription again with its saved connection string (`subconninfo`)
    and publications (`subpublications`). Repeat each option whose saved value
    differs from the default, such as `origin` (`suborigin`), `binary`
    (`subbinary`), and `streaming` (`substream`). Also set `copy_data = false`,
    because the subscriber already holds the data; the default copy would fail
    on a duplicate key or add the rows twice. Set `enabled = false` as well, so
    that replication doesn't resume before the repair that follows. For a
    subscription that was created with `origin = none`, run the following
    command on the subscriber:

    ```sql
    CREATE SUBSCRIPTION mysub
        CONNECTION 'host=n1.example.com dbname=app user=replicator'
        PUBLICATION mypub
        WITH (copy_data = false, enabled = false, origin = none);
    ```

    The new subscription belongs to the role that created it. Give it back
    to the owner that you saved before you enable it; run the following
    command on the subscriber:

    ```sql
    ALTER SUBSCRIPTION mysub OWNER TO app_owner;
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
    statements; see [Limitations](index.md#limitations).

Without replication, there is a single node. Disconnect the applications,
then run `lolor.migrate_to_native()` and `DROP EXTENSION lolor` as the only
client session.
