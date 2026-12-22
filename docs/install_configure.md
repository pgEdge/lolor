# Installing and Configuring LOLOR

You can install LOLOR with pgEdge Postgres packages or build it from source.
This page describes the prerequisites, the installation, and the server
configuration. It then describes how to create the extension, verify it, and
add the LOLOR tables to a Spock replication set.

Before you install LOLOR, make sure that each server meets the following
requirements:

- LOLOR is supported on Postgres versions 16 and later.
- To replicate large objects between nodes, each node also needs Spock 5 or
  Spock 6.
- A source build needs the Postgres build tools (`make` and a C compiler)
  and the server development files for your Postgres version.
- A source build also needs the directory that contains `pg_config` in your
  `PATH` environment variable.

## Installing LOLOR with pgEdge Postgres

LOLOR ships with pgEdge Distributed Postgres and pgEdge Enterprise Postgres, so
a pgEdge deployment provides the extension for you. The Control Plane installs
the LOLOR package on each node as part of standard cluster setup. For the
pgEdge repository and the package for your platform, see the
[pgEdge Enterprise Postgres documentation](https://docs.pgedge.com/enterprise/).

After installing the package, continue with
[Configuring Postgres for LOLOR](#configuring-postgres-for-lolor).

## Building LOLOR from Source

If you manage Postgres yourself, you can compile and install the extension from
the [source code](https://github.com/pgEdge/lolor), following the same
guidelines as any other Postgres extension built with PGXS. Make sure that your
PATH environment variable includes the directory where `pg_config` (under your
PostgreSQL installation) is located.

Use the following command to clone the repository and move into it:

```bash
git clone https://github.com/pgEdge/lolor.git
cd lolor
```

Then use the following commands to compile and install the extension:

```bash
# Replace with the directory that holds pg_config.
export PATH=/usr/pgsql-17/bin:$PATH

# compile
make USE_PGXS=1
make USE_PGXS=1 install
```

If you can't write to the Postgres installation directory, run the install
step with `sudo`. Because `sudo` resets `PATH`, pass the `pg_config` path to
`make` with the following command:

```bash
sudo make USE_PGXS=1 install PG_CONFIG=$(command -v pg_config)
```

## Configuring Postgres for LOLOR

LOLOR must be loaded when the server starts. Add LOLOR to
`shared_preload_libraries` in the `postgresql.conf` file, then restart
PostgreSQL.

If the library isn't preloaded, the following commands will fail with the
error `lolor must be loaded via "shared_preload_libraries"`:

- `CREATE EXTENSION lolor`
- `LOAD 'lolor'`
- any call to a LOLOR function

This does not affect the native `pg_catalog.lo_*` functions while LOLOR is not
installed or is disabled.

!!! hint

    The safeguard that protects large objects when the extension is dropped is
    an object access hook, which is only in place in every backend when the
    library is preloaded.

Add the following line to the `postgresql.conf` file:

```ini
shared_preload_libraries = 'lolor'
```

On a node that also runs Spock, list both libraries in the same setting:

```ini
shared_preload_libraries = 'spock,lolor'
```

You must set the `lolor.node` parameter on each node in your replication
cluster before using the extension. The value can be from 1 to 15 (0 means
unset); it is encoded in the four low bits of every large object OID LOLOR
generates, so each node must use a different value. For example, add the
following line on the first node:

```ini
lolor.node = 1
```

For every LOLOR setting, see
[LOLOR Configuration Parameters](configuration_parameters.md).

After you update the configuration, restart the server. For a source build,
run the following command as the user that owns the data directory:

```bash
pg_ctl -D /path/to/data -l /path/to/logfile restart
```

For a packaged installation, use the restart command for your platform, such
as `systemctl restart`.

## Creating the Extension

After updating the server configuration, connect to your Postgres database as a
superuser and create the extension. `CREATE EXTENSION lolor` renames the native
large object functions, so LOLOR refuses the command while any other client
session is connected to the database. Use the following command:

```sql
CREATE EXTENSION lolor;
```

While another client session is connected, the command fails with the
following error:

```text
ERROR:  cannot create the lolor extension while other sessions are connected to the database
```

LOLOR renames any existing methods in `pg_catalog.lo_*` to
`pg_catalog.lo_*_orig`, and new versions of these methods are introduced. If
you remove the extension, the renamed `pg_catalog.lo_*_orig` functions are
restored to their initial names.

In a cluster, create the extension on each node separately. With Spock 5, turn
off automatic DDL replication for the statement; otherwise Spock sends the
statement to the other nodes, where LOLOR refuses it in the apply worker. Use
the following commands on each node:

```sql
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
CREATE EXTENSION lolor;
COMMIT;
```

With Spock 6, the statement stays on the node where you run it.

## Verifying the Installation

After you create the extension, confirm that LOLOR is active in the database.
The following query returns `t` while the large object functions use LOLOR
storage:

```sql
SELECT lolor.is_enabled();
```

The following psql command shows the installed version and schema:

```sql
\dx lolor
```

The command returns output similar to the following:

```text
 Name  | Version | Schema |                  Description
-------+---------+--------+-----------------------------------------------
 lolor | 2.0.0   | lolor  | Large Objects support for logical replication
```

The following command shows the node number that LOLOR stores in new OIDs:

```sql
SHOW lolor.node;
```

The command returns the value you set for the node; a value of `0` means that
the parameter is unset.

## Configuring LOLOR

After you create the extension, you can adjust the search path and add the
LOLOR tables to a Spock replication set.

You can also change the `search_path` to pick large object related tables from
the `lolor` schema:

```sql
SET search_path=lolor,"$user",public,pg_catalog;
```

When you replicate large objects with Spock, the tables `pg_largeobject`,
`pg_largeobject_metadata` and `pg_largeobject_description` must belong to your
replication set. The third table holds the comment of each object that was
migrated from native storage; without it, a `lo_unlink()` leaves the comment
behind on the other nodes, and a node that is added or resynchronized later
does not receive the comments. Connect to the LOLOR database and add them with
`spock.repset_add_table`:

```sql
-- 'default' is Spock's built-in replication set; subscriptions consume it automatically.
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_metadata');
SELECT spock.repset_add_table('default', 'lolor.pg_largeobject_description');
```

## Next Steps

After you install and configure LOLOR, consult the following documents:

- The [Using LOLOR](using_lolor.md) document describes how applications
  create and read large objects.
- The [Adding a Node to a Cluster That Uses LOLOR](adding_a_node.md) document
  describes how to add a node to a cluster that already replicates large
  objects.
- The [Upgrading LOLOR](upgrading.md) document describes how to upgrade from
  an earlier LOLOR version.
- The [Migrating Large Objects](migrating.md) document describes how to move
  existing native large objects into LOLOR storage.
