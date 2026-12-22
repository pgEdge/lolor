# LOLOR Configuration Parameters

LOLOR adds three configuration parameters to Postgres; only a superuser can
modify the parameter settings.

The following table describes the LOLOR configuration parameters:

| Name | Type | Default | Range | Who can set it |
|------|------|---------|-------|----------------|
| `lolor.node` | integer | 0 (unset) | 0 to 15 | superuser |
| `lolor.allow_other_sessions` | boolean | off | on or off | superuser |
| `lolor.allow_unsafe_drop` | boolean | off | on or off | superuser |

## lolor.node

The `lolor.node` parameter sets the node number that LOLOR stores in each
OID that it assigns. The node number occupies the low four bits of the OID,
so objects created on different nodes never receive the same OID.

Set `lolor.node` in `postgresql.conf` on every node, and give each node a
different value from 1 to 15. A cluster can therefore have at most 15 nodes
that use LOLOR. A new value takes effect when the server reloads its
configuration; a restart isn't required.

The value 0 means that the parameter is unset. With `lolor.node` unset, a
call that needs LOLOR to assign an OID fails with the error
`value for lolor.node is not set`. Such calls include `lo_creat(-1)`,
`lo_create(0)`, `lo_import(text)` and `lo_from_bytea(0, bytea)`.

The node number matters only when LOLOR assigns the OID. An OID that you
pass to `lo_create()`, `lo_import(text, oid)` or `lo_from_bytea(oid, bytea)`
is used as given, even with `lolor.node` unset; see
[Using LOLOR](../using_lolor/index.md).

## lolor.allow_other_sessions

The `lolor.allow_other_sessions` parameter lets an operation that switches
between native and LOLOR storage run while other client sessions are
connected. Such operations include `CREATE EXTENSION lolor`,
`lolor.enable()`, `lolor.disable()`, the migration functions and a drop of
an enabled LOLOR.

Without the parameter, these operations refuse while any other client
session is connected to the database. Set the parameter for the session that
runs the operation when a connection that never uses large objects is always
present, such as an HA manager's. The parameter skips only the count of
sessions; the locks and the client-session requirement stay. A session that
used large objects before the switch gets an error and must reconnect. For
the full rules, see [Limitations](../index.md#limitations).

## lolor.allow_unsafe_drop

The `lolor.allow_unsafe_drop` parameter lets `DROP EXTENSION lolor` run
while LOLOR is enabled, while LOLOR storage still holds objects, or while
the LOLOR tables are replicated.

The parameter skips every drop check and discards the contents of LOLOR
storage. The drop still puts the native function names back, so native
large objects work afterward. Use the parameter only when you intend to
discard the objects; otherwise run `lolor.migrate_to_native()` before the
drop. For more information, see
[Migrating Large Objects](../using_lolor/migrating.md) and
[Dropping the Extension](../index.md#dropping-the-extension).
