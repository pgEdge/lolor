# Using pg_upgrade with LOLOR

The `pg_upgrade` utility is used for upgrading Postgres versions.

You can use `pg_upgrade` with the `lolor` extension installed provided that you are using LOLOR version 1.2.2 or later. If you are using an older version of LOLOR, you will need to upgrade the extension first.

Both clusters must list `lolor` in `shared_preload_libraries`; without it the new cluster cannot load LOLOR's library, so restoring the extension fails.

Before running `pg_upgrade`, you must disable `lolor`. After executing `pg_upgrade`, you can enable LOLOR. From LOLOR version 2.0.0 on, `lolor.disable()` and `lolor.enable()` refuse while any other client session is connected to the database, so disconnect other clients first. Use `psql` or another client to disable LOLOR:

```
db1_17=# SELECT lolor.disable();
```

Next, execute the upgrade. A sample `pg_upgrade` command appears below:

```
# pg_upgrade --old-datadir=/data/db1_17 \
		--new-datadir=/data/db1_18 \
		--old-bindir=/usr/lib/postgresql/17/bin \
		--new-bindir=/usr/lib/postgresql/18/bin \
		--link
```

Then, use psql to enable `lolor`:

```
db1_18=# SELECT lolor.enable();
```

Reconnect any client sessions afterwards. `lolor.enable()` and
`lolor.disable()` change which function OID owns each `pg_catalog.lo_*` name,
and libpq resolves those OIDs once per connection and caches them for the life
of the connection. A session that used a large object before the switch would
otherwise keep calling the previous implementation.
