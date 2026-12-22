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

The following examples import a file and remove the large object:

```
-- Import an operating system file as a large object:
lolor_db=# SELECT lo_import ('/etc/os-release');
 lo_import
-----------
   1100449
(1 row)

-- Return information about the large object:
lolor_db=# SELECT * FROM
        lolor.pg_largeobject where loid = 1100449;
  loid   | pageno | data                                                                  
 1100449 |      0 | \x5052455454595f4e414d453d2244656269616e20474e552f4c696e75782031322028626f6f6b776f726d29220a4e414d453d2244656269616e20474e552f4c696e7578220a56455
253494f4e5f49443d223132220a56455253494f4e3d2231322028626f6f6b776f726d29220a56455253494f4e5f434f44454e414d453d626f6f6b776f726d0a49443d64656269616e0a484f4d455f55524c3d
2268747470733a2f2f7777772e64656269616e2e6f72672f220a535550504f52545f55524c3d2268747470733a2f2f7777772e64656269616e2e6f72672f737570706f7274220a4255475f5245504f52545f5
5524c3d2268747470733a2f2f627567732e64656269616e2e6f72672f220a
(1 row)

-- Unlink a large object:
lolor_db=# SELECT lo_unlink (1100449);
 lo_unlink 
-----------
         1
(1 row)
```