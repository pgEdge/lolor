# Using LOLOR

With LOLOR enabled, the standard large object functions store large objects
in the LOLOR tables instead of the PostgreSQL system catalogs. When LOLOR
assigns an OID, it stores the node number from `lolor.node` in the four low
bits of the OID; `oid::bigint % 16` returns the node number.

The following commands create an empty large object, let LOLOR assign the
OID, and find the object in the LOLOR metadata table; in the second and third
queries, use the OID that `lo_creat()` returns:

```sql
-- Create an empty large object and let the extension assign the OID.
SELECT lo_creat(-1);

-- Find the object in lolor.pg_largeobject_metadata; the node column
-- shows the node number stored in the OID.
SELECT oid, oid::bigint % 16 AS node
  FROM lolor.pg_largeobject_metadata
 WHERE oid = 263169;

-- The PostgreSQL system catalog doesn't hold the object.
SELECT count(*) FROM pg_catalog.pg_largeobject_metadata WHERE oid = 263169;
```

On a node with `lolor.node` set to `1`, the commands return output similar to
the following:

```text
 lo_creat
----------
   263169
(1 row)

  oid   | node
--------+------
 263169 |    1
(1 row)

 count
-------
     0
(1 row)
```

When you pass an OID to `lo_create()`, LOLOR uses that OID as given. The
following commands create an empty large object with OID 200000 and show that
the OID doesn't carry the node number:

```sql
-- Create an empty large object with OID 200000.
SELECT lo_create(200000);

-- Find the object in lolor.pg_largeobject_metadata.
SELECT oid, oid::bigint % 16 AS node
  FROM lolor.pg_largeobject_metadata
 WHERE oid = 200000;
```

The commands return the following output:

```text
 lo_create
-----------
    200000
(1 row)

  oid   | node
--------+------
 200000 |    0
(1 row)
```

!!! warning

    LOLOR uses an OID that you pass to `lo_create()`, `lo_import(text, oid)`
    or `lo_from_bytea(oid, bytea)` as given. That OID doesn't carry the node
    number from `lolor.node`, so two nodes can create the same OID, and the
    two objects then conflict in replication. In a cluster, pass 0 or omit
    the OID, and LOLOR assigns an OID that carries the node number. For
    more information, see
    [LOLOR Configuration Parameters](../install_configure/configuration_parameters.md).

The `lo_import()` function reads a file on the database server host, not on
the client; the server process must be able to read the file. LOLOR revokes
`EXECUTE` on `lo_import()` and `lo_export()` from `PUBLIC`, so a
non-superuser needs that privilege granted; for more information, see
[Security Considerations](../index.md#security-considerations).

In the following example, `/tmp/example.txt` is a placeholder for a file on
the server host; in the second query, use the OID that `lo_import()` returns.
The following commands store a server-side file as a large object without
sending it through the client, and show the data that LOLOR stores:

```sql
-- Import a file on the server host as a new large object.
SELECT lo_import('/tmp/example.txt');

-- Show the data pages that LOLOR stores for the object.
SELECT * FROM lolor.pg_largeobject WHERE loid = 263185;
```

For a file that contains the line `Hello from LOLOR.`, the commands return
output similar to the following:

```text
 lo_import
-----------
    263185
(1 row)

  loid  | pageno |                  data
--------+--------+----------------------------------------
 263185 |      0 | \x48656c6c6f2066726f6d204c4f4c4f522e0a
(1 row)
```

The following command removes the large object and its data from the LOLOR
tables when you no longer need it; use the OID that `lo_import()` returns:

```sql
-- Remove the large object and its data.
SELECT lo_unlink(263185);
```

The command returns `1` when it removes the object:

```text
 lo_unlink
-----------
         1
(1 row)
```
