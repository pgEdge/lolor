# LOLOR

## Table of Contents

- [LOLOR Overview](docs/index.md)
    - [Dropping the Extension](docs/index.md#dropping-the-extension)
    - [Security Considerations](docs/index.md#security-considerations)
    - [Limitations](docs/index.md#limitations)
- [Installing and Configuring LOLOR](docs/install_configure/index.md)
    - [Configuring LOLOR](docs/install_configure/index.md#configuring-lolor)
    - [Configuring LOLOR for Replication](docs/install_configure/index.md#configuring-lolor-for-replication)
    - [LOLOR Configuration Parameters](docs/install_configure/configuration_parameters.md)
    - [Upgrading LOLOR](docs/install_configure/upgrading.md)
        - [Upgrading to 2.0.0](docs/install_configure/upgrading.md#upgrading-to-200)
- [Using LOLOR](docs/using_lolor/index.md)
    - [LOLOR Functions](docs/using_lolor/functions.md)
- [Migrating Large Objects](docs/using_lolor/migrating.md)
    - [Migrating in a Cluster with Several Nodes](docs/using_lolor/migrating.md#migrating-in-a-cluster-that-already-has-several-nodes)
- [Adding a Node to a Cluster That Uses LOLOR](docs/using_lolor/adding_a_node.md)
- [Using pg_upgrade with LOLOR](docs/pg_upgrade_with_lolor.md)
- [LOLOR Release Notes](docs/lolor_release_notes.md)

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

LOLOR ships with pgEdge Distributed Postgres and pgEdge Enterprise Postgres.
To build LOLOR from source, make sure that the directory that holds
`pg_config` is in your `PATH`. Then use the following commands:

```bash
export PATH=/usr/pgsql-17/bin:$PATH

# compile
make USE_PGXS=1
# install; this step might require sudo
make USE_PGXS=1 install
```

For more information, see
[Installing LOLOR](docs/install_configure/index.md).

## Configuration

LOLOR must be loaded when the server starts. Add the following settings to
`postgresql.conf`, giving each node in a cluster a different `lolor.node`
value from 1 to 15, and then restart Postgres:

```ini
shared_preload_libraries = 'lolor'
lolor.node = 1
```

If LOLOR isn't preloaded, `CREATE EXTENSION lolor` and `LOAD 'lolor'` fail
with the error `lolor must be loaded via "shared_preload_libraries"`. For
every setting, see
[LOLOR Configuration Parameters](docs/install_configure/configuration_parameters.md).

Connect to the database as a superuser, with no other client session
connected, and create the extension on each node. With Spock 5, turn off
automatic DDL replication for the statement:

```sql
BEGIN;
SET LOCAL spock.enable_ddl_replication = off;  -- Spock 5 only
CREATE EXTENSION lolor;
COMMIT;
```

To replicate large objects with Spock, add the three LOLOR tables to the
replication set. For the steps, see
[Configuring LOLOR for Replication](docs/install_configure/index.md#configuring-lolor-for-replication) and
[Adding a Node to a Cluster That Uses LOLOR](docs/using_lolor/adding_a_node.md).

## Using LOLOR

Applications use the standard large object functions, such as `lo_create()`
and `lo_open()`; LOLOR provides them. For examples, see
[Using LOLOR](docs/using_lolor/index.md). The following pages cover the other
tasks:

- [Migrating large objects](docs/using_lolor/migrating.md) describes
  how to move existing native large objects into LOLOR storage and back.
- [Migrating in a cluster that already has several nodes](docs/using_lolor/migrating.md#migrating-in-a-cluster-that-already-has-several-nodes)
  describes how to migrate when nodes already hold large objects.
- [Dropping the extension](docs/index.md#dropping-the-extension) describes
  how to remove LOLOR without losing large objects.
- [Using pg_upgrade with LOLOR](docs/pg_upgrade_with_lolor.md) describes how
  to upgrade Postgres to a new major version.
- [Upgrading LOLOR](docs/install_configure/upgrading.md) describes how to upgrade LOLOR from
  an earlier version.
- [LOLOR Functions](docs/using_lolor/functions.md) describes the management functions
  in the `lolor` schema.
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
