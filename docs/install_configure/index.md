# Installing and Configuring LOLOR

You can install LOLOR with pgEdge Postgres packages or build it from source.
This page describes the prerequisites, the installation, and the server
configuration. It then describes how to create the extension, verify it, and
add the LOLOR tables to a Spock replication set.

Before you install LOLOR, make sure that each server meets the following
requirements:

- LOLOR is supported on Postgres versions 16 and later.
- To replicate large objects with Spock, each node requires Spock 5 or
  Spock 6. Native logical replication can also replicate the LOLOR tables
  without Spock.
- A source build requires the Postgres build tools (`make` and a C compiler)
  and the server development files for your Postgres version.
- A source build also requires the directory that contains `pg_config` in your
  `PATH` environment variable.

## Installing LOLOR with pgEdge Postgres

Installations of pgEdge Enterprise Postgres automatically include LOLOR. You
can also add LOLOR to an existing Postgres installation with
[pgEdge packages](https://docs.pgedge.com/enterprise/) or by
[building from source](#building-lolor-from-source). The pgEdge package
repository makes installation extremely convenient by ensuring compatibility
with your pgEdge Postgres installation and satisfying dependencies.

After installing the package, continue with
[Configuring LOLOR](#configuring-lolor).

### Building LOLOR from Source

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

## Configuring LOLOR

Postgres must load the LOLOR library when the server starts. If the library
isn't loaded at startup, `CREATE EXTENSION lolor`, `LOAD 'lolor'`, and any
call to a LOLOR function will fail with the error
`lolor must be loaded via "shared_preload_libraries"`. To ensure the library
is loaded, add `lolor` to the `shared_preload_libraries` parameter in the
`postgresql.conf` file and restart the server.

To configure LOLOR, complete the following steps on each node:

1. [Configure your Postgres server](#configuring-postgres).
2. [Create the extension](#creating-the-extension).
3. [Verify the installation](#verifying-the-installation).
4. To replicate large objects,
   [configure LOLOR for replication](#configuring-lolor-for-replication) by
   adding the LOLOR tables to a Spock replication set or a publication.

!!! hint

    The safeguard that protects large objects when the extension is dropped is
    an object access hook, which is only in place in every backend when the
    library is preloaded.

### Configuring Postgres

After installing the extension, add `lolor` to the
`shared_preload_libraries` parameter in the `postgresql.conf` file. If the
parameter isn't set yet, add the following line:

```ini
shared_preload_libraries = 'lolor'
```

!!! hint

    Preloading the library doesn't change the native `pg_catalog.lo_*`
    functions; they work as usual until you create the extension, and whenever
    LOLOR is disabled.

If the parameter already lists other libraries, add `lolor` to the list
instead of replacing the setting; Postgres uses only the last line that sets
a parameter. For example:

```ini
shared_preload_libraries = 'pg_stat_statements,lolor'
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

### Creating the Extension

After updating the server configuration, connect to your Postgres database as a
superuser and create the extension. `CREATE EXTENSION lolor` renames the native
large object functions, so LOLOR refuses the command while any other client
session is connected to the database. In a cluster, create the extension on
each node separately. Choose the form for your configuration before you run
it, and run only one form on each node.

On a Spock 5 cluster, use the following form instead of the plain command. It
turns off automatic DDL replication for the statement; otherwise Spock sends
the statement to the other nodes, where LOLOR refuses it in the apply worker.
Run the following commands on each node:

```sql
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;
CREATE EXTENSION lolor;
COMMIT;
```

On a single server, on a Spock 6 cluster, or with native logical replication,
use the plain command; in a cluster, run it on each node. With Spock 6, the
statement stays on the node where you run it. Use the following command:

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

### Verifying the Installation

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

### Configuring LOLOR for Replication

After you create the extension, you can adjust the search path and add the
LOLOR tables to a Spock replication set or to a publication.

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

With native logical replication, add the same three tables to a publication
on each publisher. Use the following command to create a publication that
includes them:

```sql
CREATE PUBLICATION mypub FOR TABLE lolor.pg_largeobject,
    lolor.pg_largeobject_metadata, lolor.pg_largeobject_description;
```

To add the tables to an existing publication instead, use the following
command, and then run `ALTER SUBSCRIPTION mysub REFRESH PUBLICATION` on each
subscriber to the publication:

```sql
ALTER PUBLICATION mypub ADD TABLE lolor.pg_largeobject,
    lolor.pg_largeobject_metadata, lolor.pg_largeobject_description;
```

The publication must publish inserts, updates and deletes, which is the
default. A publication created with a narrower `publish` list doesn't replicate
LOLOR updates and deletes; use or create a publication that publishes all
three. If you create a new publication for the LOLOR tables, add it to each
subscription with `ALTER SUBSCRIPTION mysub ADD PUBLICATION newpub;`, where
`newpub` is the name of the new publication; the command also refreshes the
subscription without copying the tables it already receives.
`ALTER PUBLICATION ... ADD TABLE` fails on a publication created
`FOR ALL TABLES`, which already includes the LOLOR tables; in that case, run
`ALTER SUBSCRIPTION ... REFRESH PUBLICATION` on each subscriber so that the
subscriptions pick up the tables.
