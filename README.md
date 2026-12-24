# LOLOR

## Table of Contents

- [LOLOR Overview](docs/index.md)
    - [Security Considerations](docs/index.md#security-considerations)
    - [Limitations](docs/index.md#limitations)
- [Upgrading to LOLOR 2.0.0](docs/upgrading.md)
- [Installing and Configuring LOLOR](docs/install_configure/index.md)
    - [Configuring LOLOR](docs/install_configure/index.md#configuring-lolor)
    - [Configuring LOLOR for Replication](docs/install_configure/index.md#configuring-lolor-for-replication)
    - [LOLOR Configuration Parameters](docs/install_configure/configuration_parameters.md)
- [Using LOLOR](docs/using_lolor/index.md)
    - [Migrating Large Objects](docs/using_lolor/migrating.md)
        - [Migrating in a Cluster with Several Nodes](docs/using_lolor/migrating.md#migrating-in-a-cluster-that-already-has-several-nodes)
    - [LOLOR Functions](docs/using_lolor/functions.md)
- [Adding a Node to a Cluster That Uses LOLOR](docs/using_lolor/adding_a_node.md)
- [Using pg_upgrade with LOLOR](docs/pg_upgrade_with_lolor.md)
- [Dropping the Extension](docs/drop_extension.md)
- [LOLOR Release Notes](docs/lolor_release_notes.md)
- [License](docs/LICENSE.md)

LOLOR is an extension that makes Postgres large objects compatible with
logical replication.

Postgres stores large objects in the
[pg_largeobject](https://www.postgresql.org/docs/current/catalog-pg-largeobject.html)
catalog table. Large objects stored in catalog tables require special
handling during replication. LOLOR stores large objects in ordinary tables
in the `lolor` schema instead, so a replication tool such as Spock can
replicate them. When LOLOR assigns an OID, the OID carries the node number
set in `lolor.node`, so that objects created on different nodes do not
collide.

LOLOR requires Postgres 16 or newer.

## Installation

Installations of pgEdge Enterprise Postgres automatically include LOLOR. You
can also add LOLOR to an existing Postgres installation with
[pgEdge packages](https://docs.pgedge.com/enterprise/) or by building it from
source.

To build LOLOR from source, make sure that the directory that holds
`pg_config` is in your `PATH`. Then use the following commands to compile and
install the extension:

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

For more information, see
[Installing and Configuring LOLOR](docs/install_configure/index.md).

## Configuration

Postgres must load the LOLOR library when the server starts. Add `lolor` to
the `shared_preload_libraries` parameter in the `postgresql.conf` file, and
set a different `lolor.node` value from 1 to 15 on each node in a cluster:

```ini
shared_preload_libraries = 'lolor'
lolor.node = 1
```

If the parameter already lists other libraries, add `lolor` to the list
instead of replacing the setting; for example, use
`'pg_stat_statements,lolor'`. On a node that also runs Spock, use
`'spock,lolor'`. After you update the configuration, restart the server.

If the library isn't loaded at startup, `CREATE EXTENSION lolor`,
`LOAD 'lolor'`, and any call to a LOLOR function fail with the error
`lolor must be loaded via "shared_preload_libraries"`. For every setting, see
[LOLOR Configuration Parameters](docs/install_configure/configuration_parameters.md).

Connect to the database as a superuser, with no other client session
connected, and create the extension on each node. On a Spock 5 cluster, turn
off automatic DDL replication for the statement:

```sql
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;
CREATE EXTENSION lolor;
COMMIT;
```

On a single server, on a Spock 6 cluster, or with native logical replication,
use the plain command instead:

```sql
CREATE EXTENSION lolor;
```

To replicate large objects, add the three LOLOR tables to a Spock replication
set or to a native logical replication publication. For the steps, see
[Configuring LOLOR for Replication](docs/install_configure/index.md#configuring-lolor-for-replication)
and
[Adding a Node to a Cluster That Uses LOLOR](docs/using_lolor/adding_a_node.md).

## Using LOLOR

Applications use the standard large object functions, such as `lo_create()`
and `lo_open()`; LOLOR provides them. For examples, see
[Using LOLOR](docs/using_lolor/index.md). The following pages cover the other
tasks:

- [Upgrading to LOLOR 2.0.0](docs/upgrading.md) describes how to upgrade
  LOLOR from an earlier version.
- [Migrating Large Objects](docs/using_lolor/migrating.md) describes how to
  move existing native large objects into LOLOR storage and back.
- [Migrating in a Cluster That Already Has Several Nodes](docs/using_lolor/migrating.md#migrating-in-a-cluster-that-already-has-several-nodes)
  describes how to migrate when nodes already hold large objects.
- [LOLOR Functions](docs/using_lolor/functions.md) describes the management
  functions in the `lolor` schema.
- [Adding a Node to a Cluster That Uses LOLOR](docs/using_lolor/adding_a_node.md)
  describes how to add a node to a cluster that replicates large objects.
- [Using pg_upgrade with LOLOR](docs/pg_upgrade_with_lolor.md) describes how
  to upgrade Postgres to a new major version.
- [Dropping the Extension](docs/drop_extension.md) describes how to remove
  LOLOR without losing large objects.
- [Security Considerations](docs/index.md#security-considerations) and
  [Limitations](docs/index.md#limitations) list the restrictions to review
  before you use LOLOR.

## Documentation

The documentation source is in the `docs` directory, and `mkdocs.yml`
configures the site. To preview the documentation locally, use the
following commands:

```bash
pip install mkdocs-material
mkdocs serve
```

For more information, visit [docs.pgedge.com](https://docs.pgedge.com).

## Support & Resources

For the LOLOR documentation, see the [LOLOR Overview](docs/index.md). To
report an issue with the software, visit:

[https://github.com/pgEdge/lolor/issues](https://github.com/pgEdge/lolor/issues)

## License

This project is licensed under the [PostgreSQL License](LICENSE.md).
