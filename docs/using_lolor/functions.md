# LOLOR Functions

LOLOR installs management functions in the `lolor` schema. The schema
grants no `USAGE` to `PUBLIC`, so in practice a superuser calls these
functions. Applications keep using the standard large object functions, such
as `lo_create()` and `lo_open()`, which LOLOR provides in `pg_catalog`.

The following table describes the functions in the `lolor` schema:

| Function | Returns | Description |
|----------|---------|-------------|
| `lolor.enable()` | `boolean` | Switches the large object functions to LOLOR storage. |
| `lolor.disable()` | `boolean` | Switches the large object functions back to native storage. |
| `lolor.is_enabled()` | `boolean` | Reports whether the large object functions use LOLOR storage. |
| `lolor.digest()` | table | Returns one row per object in LOLOR storage, with a hash of its pages. |
| `lolor.check_orphans()` | table | Lists objects whose owner, grantee or grantor role no longer exists. |
| `lolor.fix_orphans(new_owner regrole)` | `bigint` | Repairs the objects that `check_orphans()` reports. |
| `lolor.migrate_from_native(peer_oids oid[] DEFAULT NULL)` | `bigint` | Moves every native large object on the node where it runs into LOLOR storage. |
| `lolor.migrate_to_native()` | `bigint` | Moves every object in LOLOR storage on the node where it runs back to native storage. |
| `lolor.native_lo_oids()` | `setof oid` | Returns the OIDs of the native large objects on this node. |

Functions whose names start with an underscore, and
`lolor.migrate_storage()`, are internal; don't call them directly.

## Enabling and Disabling LOLOR

The `lolor.enable()` and `lolor.disable()` functions swap the names of the
native and LOLOR large object functions in `pg_catalog`. Each returns `true`
when it switches, and `false` with a notice when LOLOR is already in the
requested state. `lolor.is_enabled()` returns `true` while the LOLOR
functions are in place.

Both functions refuse while another client session is connected to the
database; see
[lolor.allow_other_sessions](../install_configure/configuration_parameters.md#lolorallow_other_sessions).
Reconnect existing client sessions after either call. To check the current
state, use the following command:

```sql
SELECT lolor.is_enabled();
```

## lolor.digest()

The `lolor.digest()` function returns one row for each object in LOLOR
storage. Compare its output across nodes to confirm that the nodes hold the
same objects. The function reads every page, so run it as a check and not
on a schedule.

The function returns the following columns:

- `loid` (`oid`) is the OID of the large object.
- `lomowner` (`name`) is the name of the owner.
- `lomacl` (`aclitem[]`) is the access privilege list.
- `description` (`text`) is the comment on the object.
- `npages` (`bigint`) is the number of pages.
- `nbytes` (`bigint`) is the total size of the data in bytes.
- `digest` (`text`) is an MD5 hash of the pages and their page numbers.

## lolor.check_orphans()

The `lolor.check_orphans()` function lists the objects in LOLOR storage
that refer to a role that no longer exists. `DROP ROLE` doesn't see these
objects; see [Limitations](../index.md#limitations).

The function returns the following columns:

- `loid` (`oid`) is the OID of the large object.
- `role_oid` (`oid`) is the OID of the dropped role.
- `role_kind` (`text`) is `owner`, `grantee` or `grantor`.

## lolor.fix_orphans()

The `lolor.fix_orphans(new_owner regrole)` function repairs what
`check_orphans()` reports, and returns the number of objects that it
changed. The `new_owner` role takes over each object whose owner no longer
exists. Grants that the old owner made survive with `new_owner` as the
grantor, as they do under `REASSIGN OWNED`. The function removes entries
that name any other dropped role. Only a superuser can run it.

Use the following commands to find orphaned objects and give them to the
`postgres` role; name a different role to pick another owner:

```sql
SELECT * FROM lolor.check_orphans();
SELECT lolor.fix_orphans('postgres');
```

## Migration Functions

The migration functions move large objects between native and LOLOR
storage. Each returns the number of objects that it moved, and 0 when there
is nothing to move. `lolor.migrate_from_native()` returns -1 with a warning
when it refuses because of a logical replication slot;
`lolor.migrate_to_native()` raises an error instead.

Pass the OIDs from `lolor.native_lo_oids()` on the other nodes as
`peer_oids`; `lolor.migrate_from_native()` then refuses when an OID
collides. For the procedures, see the following sections:

- [Native to LOLOR (Manual)](migrating.md#native-to-lolor-manual)
- [LOLOR to Native (Before DROP EXTENSION)](migrating.md#lolor-to-native-before-drop-extension)
- [Migrating in a Cluster That Already Has Several Nodes](migrating.md#migrating-in-a-cluster-that-already-has-several-nodes)
- [Dropping the Extension](../index.md#dropping-the-extension)
