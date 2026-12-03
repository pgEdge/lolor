/* lolor--1.2.3--2.0.0.sql */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "ALTER EXTENSION lolor UPDATE" to load this file. \quit

/*
 * Refuse while lolor.node is configured with a value the server rejects.
 *
 * Through 1.2.3 the setting accepted 16, although a generated OID has four
 * bits for the node id.  A node configured that way worked, with node bits
 * that read back as 0.  From 2.0.0 the bound is 15: the server rejects the
 * configured 16 at startup with a line in the log, lolor.node falls back to
 * 0, which means unset, and every call that creates a large object fails.
 * Nothing else points the operator at the cause, so stop the update here and
 * say what to change.
 *
 * The running value cannot tell a rejected 16 from a node id that was never
 * set, and a new installation may legitimately set it after CREATE
 * EXTENSION, so look at what is configured instead.
 *
 * Offer each configured value to the server with set_config() and see
 * whether it is taken.  That way the server's own parsing decides, whatever
 * way the value is written (16, 0x10, 020, +16, 16.0).
 *
 * Configuration files (postgresql.auto.conf included): only the last entry
 * counts, because a later line overrides an earlier one.  The error column
 * of pg_file_settings is not enough here: when the file has an unrelated
 * mistake, such as an unknown parameter, the server stops before it
 * validates any value and the column stays empty.
 *
 * Per-database and per-role settings: only settings that can apply to a
 * session in this database are looked at; one on another database is that
 * database's concern, and its own update reports it.
 */
DO $$
DECLARE
  sources text[] := '{}';
  running text := pg_catalog.current_setting('lolor.node');
  s       record;
BEGIN
  FOR s IN
    SELECT pg_catalog.format('%s (lolor.node = %s)', l.sourcefile, l.setting)
             AS src,
           l.setting AS val
      FROM (SELECT f.sourcefile, f.setting
              FROM pg_catalog.pg_file_settings f
             WHERE pg_catalog.lower(f.name) = 'lolor.node'
             ORDER BY f.seqno DESC
             LIMIT 1) l
    UNION ALL
    SELECT CASE
             WHEN rs.setdatabase = 0 AND rs.setrole = 0 THEN
               pg_catalog.format('ALTER ROLE ALL SET lolor.node = %s', v.val)
             WHEN rs.setrole = 0 THEN
               pg_catalog.format('ALTER DATABASE %I SET lolor.node = %s',
                                 d.datname, v.val)
             WHEN rs.setdatabase = 0 THEN
               pg_catalog.format('ALTER ROLE %I SET lolor.node = %s',
                                 r.rolname, v.val)
             ELSE
               pg_catalog.format('ALTER ROLE %I IN DATABASE %I SET lolor.node = %s',
                                 r.rolname, d.datname, v.val)
           END AS src,
           v.val
      FROM pg_catalog.pg_db_role_setting rs
           LEFT JOIN pg_catalog.pg_database d ON d.oid = rs.setdatabase
           LEFT JOIN pg_catalog.pg_roles r ON r.oid = rs.setrole,
           pg_catalog.unnest(rs.setconfig) AS c,
           LATERAL (SELECT pg_catalog.substr(c, 12) AS val) v
     WHERE pg_catalog.lower(pg_catalog.substr(c, 1, 11)) = 'lolor.node='
       AND (rs.setdatabase = 0
            OR d.datname = pg_catalog.current_database())
     ORDER BY 1
  LOOP
    BEGIN
      PERFORM pg_catalog.set_config('lolor.node', s.val, true);
    EXCEPTION WHEN invalid_parameter_value THEN
      sources := sources || s.src;
    END;
  END LOOP;

  -- An accepted value was applied to this transaction; put the old one back.
  PERFORM pg_catalog.set_config('lolor.node', running, true);

  IF pg_catalog.cardinality(sources) > 0 THEN
    RAISE EXCEPTION 'lolor.node is configured with a value the server rejects: %',
                    pg_catalog.array_to_string(sources, '; ')
      USING DETAIL = 'lolor 2.0.0 accepts node ids 1 through 15. The server '
                     'ignores any other value and uses the next setting that '
                     'applies, or 0 (unset) if there is none, in which case '
                     'large objects cannot be created on this node.',
            HINT = 'Set lolor.node to a value from 1 to 15 that no other node '
                   'uses, then run this command again. A change in a '
                   'configuration file needs a reload first. A database or '
                   'role setting is changed with ALTER DATABASE or ALTER ROLE.';
  END IF;
END;
$$;

-- Warn if there are active streaming replicas — they need lolor installed too
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_stat_replication WHERE state = 'streaming') THEN
    RAISE NOTICE 'lolor: active streaming replica(s) detected. '
      'Ensure the lolor extension is also installed on each replica, '
      'otherwise large object operations will fail if a replica is promoted.';
  END IF;
END;
$$;

/*
 * Restore the ACLs on the server-side file access functions.
 *
 * pg_catalog.lo_import() and lo_export() read and write files as the account
 * PostgreSQL runs under, so core revokes EXECUTE on them from PUBLIC.  lolor
 * replaces them by renaming the originals to *_orig and creating its own.  An
 * ACL belongs to a function rather than to a name, so the restriction stayed
 * on the parked original while each replacement was created with the default
 * of EXECUTE TO PUBLIC.  Every version through 1.2.3 is affected.
 *
 * Revoke on both spellings, since the installation may be enabled or
 * disabled.  Revoking on an already restricted function is a no-op.
 */
DO $$
DECLARE
  target text;
BEGIN
  FOREACH target IN ARRAY ARRAY[
    'lo_import(text)',
    'lo_import(text,oid)',
    'lo_export(oid,text)',
    'lolor_lo_import(text)',
    'lolor_lo_import(text,oid)',
    'lolor_lo_export(oid,text)'
  ]
  LOOP
    IF to_regprocedure('pg_catalog.' || target) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON FUNCTION pg_catalog.%s FROM PUBLIC', target);
    END IF;
  END LOOP;
END;
$$;

/*
 * Refuse unless the loaded library matches this extension version.  For the
 * operations that do not need sole access; the others get it from
 * _require_no_other_sessions().  Executable by everyone, since
 * check_orphans() can be granted to non-superusers.
 */
CREATE FUNCTION lolor._require_version_match(what text)
RETURNS void
AS 'MODULE_PATHNAME', 'lolor_require_version_match'
LANGUAGE C STRICT STABLE;

/*
 * An ACL whose entries were all revoked is an empty one-dimensional array,
 * written "{}".  Reading "{}" back from text, as a dump and restore or a copy
 * in text form does, gives an array with no dimensions, which aclexplode()
 * and the rest of the ACL code reject with "ACL arrays must be
 * one-dimensional".  Both hold no entries, so for aclexplode(), which skips a
 * NULL, return NULL for either.
 */
CREATE FUNCTION lolor._acl_or_null(acl aclitem[])
RETURNS aclitem[] AS $$
  SELECT CASE WHEN pg_catalog.array_ndims(acl) = 1 THEN acl END
$$ LANGUAGE sql IMMUTABLE STRICT;

/*
 * Large objects in lolor storage that refer to a role which no longer exists,
 * as owner, grantee or grantor.
 *
 * Objects in lolor storage are rows in ordinary tables, so they cannot
 * participate in pg_shdepend: DROP ROLE will not notice them the way it
 * notices native large objects.  That is inherent to storing them outside the
 * catalogs; this function makes the consequence findable, and fix_orphans()
 * repairs it.  EXECUTE is revoked from PUBLIC, and the lolor tables carry no
 * grants, so in practice a superuser runs it.
 */
CREATE FUNCTION lolor.check_orphans()
RETURNS TABLE (loid oid, role_oid oid, role_kind text) AS $$
  SELECT lolor._require_version_match('check for orphaned large objects');
  SELECT m.oid, m.lomowner, 'owner'
  FROM lolor.pg_largeobject_metadata m
  WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = m.lomowner)
  UNION
  SELECT m.oid, a.grantee, 'grantee'
  FROM lolor.pg_largeobject_metadata m,
       pg_catalog.aclexplode(lolor._acl_or_null(m.lomacl)) a
  WHERE a.grantee <> 0
    AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = a.grantee)
  UNION
  SELECT m.oid, a.grantor, 'grantor'
  FROM lolor.pg_largeobject_metadata m,
       pg_catalog.aclexplode(lolor._acl_or_null(m.lomacl)) a
  WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = a.grantor)
  ORDER BY 1, 3, 2
$$ LANGUAGE sql STABLE;

REVOKE ALL ON FUNCTION lolor.check_orphans() FROM PUBLIC;

/*
 * Repair what check_orphans() reports.  Objects whose owner is gone go to
 * new_owner, and the ACL is rebuilt the way core's aclnewowner() does it: the
 * old owner is replaced by new_owner wherever it appears as grantee or
 * grantor, entries that then coincide are merged, and only entries that still
 * name a missing role are dropped.  Grants the old owner made therefore
 * survive, as they do under REASSIGN OWNED.  Returns the number of objects
 * changed.
 *
 * One UPDATE is essential: the ACL rewrite has to see the old owner, and a
 * separate UPDATE of lomowner would already have lost it.
 */
CREATE FUNCTION lolor.fix_orphans(new_owner regrole)
RETURNS bigint AS $$
DECLARE
  fixed bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = current_user AND rolsuper) THEN
    RAISE EXCEPTION 'must be superuser to repair orphaned large objects';
  END IF;

  PERFORM lolor._require_version_match('repair orphaned large objects');

  -- regrole accepts a bare OID without checking it, and a role that does not
  -- exist would turn its grants into entries that the rebuild below drops.
  IF new_owner IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = new_owner) THEN
    RAISE EXCEPTION 'role % does not exist', coalesce(new_owner::oid::text, 'NULL')
      USING HINT = 'Pass an existing role to take over the orphaned objects.';
  END IF;

  WITH o AS (
    SELECT m.oid, m.lomowner AS old_owner, m.lomacl,
           lolor._acl_or_null(m.lomacl) AS acl,
           r.oid IS NULL AS owner_dead,
           pg_catalog.quote_ident(coalesce(r.rolname, nr.rolname)) AS owner_name
    FROM lolor.pg_largeobject_metadata m
    LEFT JOIN pg_catalog.pg_roles r ON r.oid = m.lomowner
    JOIN pg_catalog.pg_roles nr ON nr.oid = new_owner)
  UPDATE lolor.pg_largeobject_metadata m
     SET lomowner = CASE WHEN o.owner_dead THEN new_owner::oid ELSE m.lomowner END,
         -- aclexplode() yields one row per privilege.  Substitute the owner,
         -- OR the grant option per privilege where entries now coincide, and
         -- rebuild exactly one aclitem per (grantee, grantor) through the
         -- aclitem input syntax: an ACL must not hold two entries for the
         -- same pair, since GRANT and REVOKE update only the first, and
         -- makeaclitem() cannot mix grant options within one entry.  Large
         -- objects carry only SELECT (r) and UPDATE (w).  An explicit ACL
         -- with no entries left keeps one entry that grants the owner
         -- nothing.  NULL would hand the owner the default privileges back,
         -- and '{}' gives an array with no dimensions, which the ACL code
         -- rejects; an empty one-dimensional array cannot be written in SQL.
         lomacl = CASE WHEN o.lomacl IS NULL THEN NULL ELSE coalesce((
           SELECT array_agg(s.item ORDER BY s.grantee, s.grantor)
           FROM (SELECT p.grantee, p.grantor,
                        format('%s=%s/%s',
                               CASE WHEN p.grantee = 0 THEN '' ELSE quote_ident(ge.rolname) END,
                               string_agg(CASE p.privilege_type WHEN 'SELECT' THEN 'r' WHEN 'UPDATE' THEN 'w' END
                                          || CASE WHEN p.grantable THEN '*' ELSE '' END,
                                          '' ORDER BY p.privilege_type),
                               quote_ident(gr.rolname))::pg_catalog.aclitem AS item
                 FROM (SELECT CASE WHEN o.owner_dead AND a.grantee = o.old_owner
                                   THEN new_owner::oid ELSE a.grantee END AS grantee,
                              CASE WHEN o.owner_dead AND a.grantor = o.old_owner
                                   THEN new_owner::oid ELSE a.grantor END AS grantor,
                              a.privilege_type,
                              bool_or(a.is_grantable) AS grantable
                       FROM pg_catalog.aclexplode(o.acl) a
                       GROUP BY 1, 2, 3) p
                 LEFT JOIN pg_catalog.pg_roles ge ON ge.oid = p.grantee
                 JOIN pg_catalog.pg_roles gr ON gr.oid = p.grantor
                 WHERE p.grantee = 0 OR ge.oid IS NOT NULL
                 GROUP BY p.grantee, p.grantor, ge.rolname, gr.rolname) s),
           ARRAY[pg_catalog.format('%s=/%s', o.owner_name, o.owner_name)::pg_catalog.aclitem]) END
    FROM o
   WHERE m.oid = o.oid
     AND (o.owner_dead
          OR EXISTS (SELECT 1 FROM pg_catalog.aclexplode(o.acl) a
                     WHERE (a.grantee <> 0
                            AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = a.grantee))
                        OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles r WHERE r.oid = a.grantor)));
  GET DIAGNOSTICS fixed = ROW_COUNT;

  RETURN fixed;
END;
$$ LANGUAGE plpgsql VOLATILE;

REVOKE ALL ON FUNCTION lolor.fix_orphans(regrole) FROM PUBLIC;

/*
 * Remove the bogus pg_shdepend rows left by earlier versions.
 *
 * Through 1.2.3, creating a large object recorded a pg_shdepend row whose
 * classId was the OID of lolor.pg_largeobject -- an ordinary table, not a
 * catalog the dependency machinery can describe.  DROP ROLE on any role that
 * had created one failed with "unrecognized object class", and the rows were
 * never removed.
 *
 * pg_shdepend is shared across the cluster, so restrict the delete to this
 * database: the same classId in another database is an unrelated relation.
 */
DELETE FROM pg_catalog.pg_shdepend
WHERE dbid = (SELECT oid FROM pg_catalog.pg_database
               WHERE datname = current_database())
  AND classid IN ('lolor.pg_largeobject'::regclass,
                  'lolor.pg_largeobject_metadata'::regclass);

/*
 * Hardened enable / disable / is_enabled.
 */

/*
 * Refuse unless the loaded library matches this extension version, the
 * caller is a client session, and no other client session is connected to
 * this database.
 *
 * Renaming the pg_catalog large object functions cannot be made atomic for
 * other backends: a rename keeps the function OID, so a session that has
 * already resolved lo_open() keeps calling the previous implementation, and
 * neither cached plans nor libpq's fastpath OIDs are invalidated.  Require
 * sole access instead, as ALTER DATABASE ... RENAME does.  The check is in
 * C, so it is the loaded library that decides, and it takes
 * AccessExclusiveLock on the database before counting: a session that is
 * connecting either shows up in the count or waits until the caller's
 * transaction ends.
 *
 * A superuser can set lolor.allow_other_sessions to skip the count, for
 * connections that never use large objects, such as an HA manager's.  Large
 * object calls take a lock that this check takes exclusively, so the switch
 * waits for transactions using large objects, and every call checks that
 * the function it reached is still the one in use.
 */
CREATE FUNCTION lolor._require_no_other_sessions(what text)
RETURNS void
AS 'MODULE_PATHNAME', 'lolor_require_no_other_sessions'
LANGUAGE C STRICT VOLATILE;

REVOKE ALL ON FUNCTION lolor._require_no_other_sessions(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION lolor.is_enabled()
RETURNS boolean AS $$
DECLARE
  parked_present boolean;
  orig_present   boolean;
BEGIN
  -- Exact signatures, qualified to pg_catalog: see the note in lolor.enable().
  parked_present := to_regprocedure('pg_catalog.lolor_lo_open(oid,int4)') IS NOT NULL;
  orig_present   := to_regprocedure('pg_catalog.lo_open_orig(oid,int4)') IS NOT NULL;

  IF parked_present = orig_present THEN
    RAISE EXCEPTION 'lolor is in inconsistent state'
      USING DETAIL = format('pg_catalog.lolor_lo_open present: %s; pg_catalog.lo_open_orig present: %s',
                            parked_present, orig_present);
  END IF;

  -- Our functions parked under lolor_* means the native ones are in place.
  RETURN NOT parked_present;
END;
$$ LANGUAGE plpgsql STRICT STABLE;


/*
 * Disable lolor functionality.
 *
 * Parks the lolor implementations under pg_catalog.lolor_* and restores the
 * native pg_catalog names from their *_orig parking spot.  Creates and drops
 * nothing.  Returns true on success, false on a handled no-op.
 */
CREATE OR REPLACE FUNCTION lolor.disable()
RETURNS boolean AS $$
BEGIN
  PERFORM lolor._require_no_other_sessions('disable lolor');

  -- The probes below are a check-then-act, but no lock is needed: the whole
  -- body runs in one transaction, so a concurrent caller that loses the race
  -- fails on a rename and rolls back, leaving the state consistent.
  -- Probe exact signatures in pg_catalog.  Earlier versions matched on
  -- proname alone across every schema, so any user with CREATE on any schema
  -- could squat 'lolor_lo_open' and wedge lolor into a permanent
  -- 'inconsistent state', which also blocked DROP EXTENSION.
  IF to_regprocedure('pg_catalog.lo_close_orig(int4)') IS NULL THEN
    RAISE NOTICE 'lolor is already disabled';
    RETURN false;
  END IF;
  IF to_regprocedure('pg_catalog.lolor_lo_open(oid,int4)') IS NOT NULL THEN
    RAISE NOTICE 'lolor.disable() has been called before';
    RETURN false;
  END IF;

  ALTER FUNCTION pg_catalog.lo_open(oid, int4) RENAME TO lolor_lo_open;
  ALTER FUNCTION pg_catalog.lo_open_orig(oid, int4) RENAME TO lo_open;
  ALTER FUNCTION pg_catalog.lo_close(int4) RENAME TO lolor_lo_close;
  ALTER FUNCTION pg_catalog.lo_close_orig(int4) RENAME TO lo_close;
  ALTER FUNCTION pg_catalog.lo_creat(integer) RENAME TO lolor_lo_creat;
  ALTER FUNCTION pg_catalog.lo_creat_orig(integer) RENAME TO lo_creat;
  ALTER FUNCTION pg_catalog.lo_create(oid) RENAME TO lolor_lo_create;
  ALTER FUNCTION pg_catalog.lo_create_orig(oid) RENAME TO lo_create;
  ALTER FUNCTION pg_catalog.loread(integer, integer) RENAME TO lolor_loread;
  ALTER FUNCTION pg_catalog.loread_orig(integer, integer) RENAME TO loread;
  ALTER FUNCTION pg_catalog.lowrite(integer, bytea) RENAME TO lolor_lowrite;
  ALTER FUNCTION pg_catalog.lowrite_orig(integer, bytea) RENAME TO lowrite;
  ALTER FUNCTION pg_catalog.lo_export(oid, text) RENAME TO lolor_lo_export;
  ALTER FUNCTION pg_catalog.lo_export_orig(oid, text) RENAME TO lo_export;
  ALTER FUNCTION pg_catalog.lo_from_bytea(oid, bytea) RENAME TO lolor_lo_from_bytea;
  ALTER FUNCTION pg_catalog.lo_from_bytea_orig(oid, bytea) RENAME TO lo_from_bytea;
  ALTER FUNCTION pg_catalog.lo_get(oid) RENAME TO lolor_lo_get;
  ALTER FUNCTION pg_catalog.lo_get_orig(oid) RENAME TO lo_get;
  ALTER FUNCTION pg_catalog.lo_get(oid, bigint, integer) RENAME TO lolor_lo_get;
  ALTER FUNCTION pg_catalog.lo_get_orig(oid, bigint, integer) RENAME TO lo_get;
  ALTER FUNCTION pg_catalog.lo_import(text) RENAME TO lolor_lo_import;
  ALTER FUNCTION pg_catalog.lo_import_orig(text) RENAME TO lo_import;
  ALTER FUNCTION pg_catalog.lo_import(text, oid) RENAME TO lolor_lo_import;
  ALTER FUNCTION pg_catalog.lo_import_orig(text, oid) RENAME TO lo_import;
  ALTER FUNCTION pg_catalog.lo_lseek(integer, integer, integer) RENAME TO lolor_lo_lseek;
  ALTER FUNCTION pg_catalog.lo_lseek_orig(integer, integer, integer) RENAME TO lo_lseek;
  ALTER FUNCTION pg_catalog.lo_lseek64(integer, bigint, integer) RENAME TO lolor_lo_lseek64;
  ALTER FUNCTION pg_catalog.lo_lseek64_orig(integer, bigint, integer) RENAME TO lo_lseek64;
  ALTER FUNCTION pg_catalog.lo_put(oid, bigint, bytea) RENAME TO lolor_lo_put;
  ALTER FUNCTION pg_catalog.lo_put_orig(oid, bigint, bytea) RENAME TO lo_put;
  ALTER FUNCTION pg_catalog.lo_tell(integer) RENAME TO lolor_lo_tell;
  ALTER FUNCTION pg_catalog.lo_tell_orig(integer) RENAME TO lo_tell;
  ALTER FUNCTION pg_catalog.lo_tell64(integer) RENAME TO lolor_lo_tell64;
  ALTER FUNCTION pg_catalog.lo_tell64_orig(integer) RENAME TO lo_tell64;
  ALTER FUNCTION pg_catalog.lo_truncate(integer, integer) RENAME TO lolor_lo_truncate;
  ALTER FUNCTION pg_catalog.lo_truncate_orig(integer, integer) RENAME TO lo_truncate;
  ALTER FUNCTION pg_catalog.lo_truncate64(integer, bigint) RENAME TO lolor_lo_truncate64;
  ALTER FUNCTION pg_catalog.lo_truncate64_orig(integer, bigint) RENAME TO lo_truncate64;
  ALTER FUNCTION pg_catalog.lo_unlink(oid) RENAME TO lolor_lo_unlink;
  ALTER FUNCTION pg_catalog.lo_unlink_orig(oid) RENAME TO lo_unlink;

  -- Renaming changes which OID owns the name lo_open, and libpq caches the
  -- large object fastpath OIDs per connection: sessions that touched a large
  -- object before this call still reach the previous implementation, and
  -- lolor refuses those calls until they reconnect.
  RAISE NOTICE 'lolor: reconnect existing client sessions; they cache large object function OIDs';

  RETURN true;
END;
$$ LANGUAGE plpgsql STRICT VOLATILE;


/*
 * Enable lolor functionality, undoing lolor.disable().
 */
CREATE OR REPLACE FUNCTION lolor.enable()
RETURNS boolean AS $$
BEGIN
  PERFORM lolor._require_no_other_sessions('enable lolor');

  -- The probes below are a check-then-act, but no lock is needed: the whole
  -- body runs in one transaction, so a concurrent caller that loses the race
  -- fails on a rename and rolls back, leaving the state consistent.
  -- Probe exact signatures in pg_catalog.  Earlier versions matched on
  -- proname alone across every schema, so any user with CREATE on any schema
  -- could squat 'lolor_lo_open' and wedge lolor into a permanent
  -- 'inconsistent state', which also blocked DROP EXTENSION.
  IF to_regprocedure('pg_catalog.lolor_lo_open(oid,int4)') IS NULL THEN
    RAISE NOTICE 'lolor is already enabled';
    RETURN false;
  END IF;
  IF to_regprocedure('pg_catalog.lo_close_orig(int4)') IS NOT NULL THEN
    RAISE NOTICE 'lolor.enable() has been called before';
    RETURN false;
  END IF;

  ALTER FUNCTION pg_catalog.lo_open(oid, int4) RENAME TO lo_open_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_open(oid, int4) RENAME TO lo_open;
  ALTER FUNCTION pg_catalog.lo_close(int4) RENAME TO lo_close_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_close(int4) RENAME TO lo_close;
  ALTER FUNCTION pg_catalog.lo_creat(integer) RENAME TO lo_creat_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_creat(integer) RENAME TO lo_creat;
  ALTER FUNCTION pg_catalog.lo_create(oid) RENAME TO lo_create_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_create(oid) RENAME TO lo_create;
  ALTER FUNCTION pg_catalog.loread(integer, integer) RENAME TO loread_orig;
  ALTER FUNCTION pg_catalog.lolor_loread(integer, integer) RENAME TO loread;
  ALTER FUNCTION pg_catalog.lowrite(integer, bytea) RENAME TO lowrite_orig;
  ALTER FUNCTION pg_catalog.lolor_lowrite(integer, bytea) RENAME TO lowrite;
  ALTER FUNCTION pg_catalog.lo_export(oid, text) RENAME TO lo_export_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_export(oid, text) RENAME TO lo_export;
  ALTER FUNCTION pg_catalog.lo_from_bytea(oid, bytea) RENAME TO lo_from_bytea_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_from_bytea(oid, bytea) RENAME TO lo_from_bytea;
  ALTER FUNCTION pg_catalog.lo_get(oid) RENAME TO lo_get_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_get(oid) RENAME TO lo_get;
  ALTER FUNCTION pg_catalog.lo_get(oid, bigint, integer) RENAME TO lo_get_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_get(oid, bigint, integer) RENAME TO lo_get;
  ALTER FUNCTION pg_catalog.lo_import(text) RENAME TO lo_import_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_import(text) RENAME TO lo_import;
  ALTER FUNCTION pg_catalog.lo_import(text, oid) RENAME TO lo_import_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_import(text, oid) RENAME TO lo_import;
  ALTER FUNCTION pg_catalog.lo_lseek(integer, integer, integer) RENAME TO lo_lseek_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_lseek(integer, integer, integer) RENAME TO lo_lseek;
  ALTER FUNCTION pg_catalog.lo_lseek64(integer, bigint, integer) RENAME TO lo_lseek64_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_lseek64(integer, bigint, integer) RENAME TO lo_lseek64;
  ALTER FUNCTION pg_catalog.lo_put(oid, bigint, bytea) RENAME TO lo_put_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_put(oid, bigint, bytea) RENAME TO lo_put;
  ALTER FUNCTION pg_catalog.lo_tell(integer) RENAME TO lo_tell_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_tell(integer) RENAME TO lo_tell;
  ALTER FUNCTION pg_catalog.lo_tell64(integer) RENAME TO lo_tell64_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_tell64(integer) RENAME TO lo_tell64;
  ALTER FUNCTION pg_catalog.lo_truncate(integer, integer) RENAME TO lo_truncate_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_truncate(integer, integer) RENAME TO lo_truncate;
  ALTER FUNCTION pg_catalog.lo_truncate64(integer, bigint) RENAME TO lo_truncate64_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_truncate64(integer, bigint) RENAME TO lo_truncate64;
  ALTER FUNCTION pg_catalog.lo_unlink(oid) RENAME TO lo_unlink_orig;
  ALTER FUNCTION pg_catalog.lolor_lo_unlink(oid) RENAME TO lo_unlink;

  -- Renaming changes which OID owns the name lo_open, and libpq caches the
  -- large object fastpath OIDs per connection: sessions that touched a large
  -- object before this call still reach the previous implementation, and
  -- lolor refuses those calls until they reconnect.
  RAISE NOTICE 'lolor: reconnect existing client sessions; they cache large object function OIDs';

  RETURN true;
END;
$$ LANGUAGE plpgsql STRICT VOLATILE;

/*
 * Re-register the drop cleanup for every spelling of the drop.
 *
 * DROP SCHEMA lolor CASCADE and DROP OWNED BY reach the extension by
 * dependency cascade rather than as DROP EXTENSION, and fire under their own
 * command tags.  Without them the cleanup never runs, the large objects are
 * destroyed with the lolor tables, and pg_catalog is left without a working
 * lo_open().  Tags cannot be altered in place, so re-create the trigger.
 */
DROP EVENT TRIGGER lo_on_drop_extension;
CREATE EVENT TRIGGER lo_on_drop_extension
	ON ddl_command_start
	WHEN tag IN ('DROP EXTENSION', 'DROP SCHEMA', 'DROP OWNED')
	EXECUTE FUNCTION pg_catalog.lo_on_drop_extension();
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;

/*
 * Comment parking.
 *
 * COMMENT ON LARGE OBJECT stores its text in pg_description keyed by
 * (classoid = 'pg_largeobject', objoid = loid).  While an object lives in
 * lolor storage there is no catalog object for that row to describe, so the
 * comment is parked here and restored on the way back.  Without this it is
 * silently lost the first time an object is migrated.
 */
CREATE TABLE lolor.pg_largeobject_description(
	loid		oid NOT NULL,
	description	text NOT NULL,
	CONSTRAINT pg_largeobject_description_pkey PRIMARY KEY (loid));
SELECT pg_catalog.pg_extension_config_dump('lolor.pg_largeobject_description', '');

/*
 * Storage relocation mechanism.
 *
 * lolor.migrate_storage() moves every large object from one store to the
 * other by copying tuples directly between the two relations, which have
 * identical layouts by construction.  It carries ownership, ACLs and comments
 * across, verifies the layouts at run time, and removes native objects
 * through the same deletion path DROP uses.
 *
 * This is the mechanism only.  Policy -- privileges and the interaction with
 * logical replication -- lives in the wrappers below, which are the supported
 * entry points.
 */
CREATE FUNCTION lolor.migrate_storage(to_native boolean)
	RETURNS bigint
	AS 'MODULE_PATHNAME', 'lolor_migrate_storage'
	LANGUAGE C STRICT VOLATILE;

REVOKE ALL ON FUNCTION lolor.migrate_storage(boolean) FROM PUBLIC;

/*
 * Shared replication guard.
 *
 * Both migration directions face the same question: the row movement is a
 * node-local storage relocation, but logical decoding cannot tell that apart
 * from ordinary DML.  If a subscriber decodes it, the two nodes diverge.
 *
 * Returns true when repair mode was engaged and the caller must turn it off,
 * false when no suppression was needed, and NULL when the migration must be
 * refused.  NULL is only ever returned when strict_mode is false; a strict
 * caller gets an ERROR instead.
 */
CREATE FUNCTION lolor._migration_guard(strict_mode boolean, refuse_hint text)
RETURNS boolean AS $$
DECLARE
  lr_slots      boolean;
  foreign_slots boolean;
  spock_ready   boolean;
BEGIN
  -- Take the migration's transaction ID before looking for slots.  A new
  -- logical slot shows up in pg_replication_slots before it logs the
  -- transactions that are running, and it decodes none of those: it waits
  -- for them to finish first.  So a slot is either seen below, or it is
  -- created while this transaction already has its ID and never decodes
  -- it.  Without the ID, a slot created between this check and the first
  -- write would decode the migration.
  --
  -- That does not hold for a slot copied with
  -- pg_copy_logical_replication_slot() from one in another database: the
  -- copy starts where the original was, without waiting.  Closing that
  -- would mean refusing whenever any database has a logical slot.
  PERFORM pg_catalog.pg_current_xact_id();

  -- Before 16.4 a new slot can also skip the wait, by loading a snapshot
  -- that a slot already decoding, in this database or another, saved to
  -- disk.  Refuse there while any logical slot exists in the cluster.
  IF pg_catalog.current_setting('server_version_num')::integer
       BETWEEN 160000 AND 160003
     AND EXISTS (SELECT 1 FROM pg_catalog.pg_replication_slots
                  WHERE slot_type = 'logical') THEN
    IF strict_mode THEN
      RAISE EXCEPTION 'cannot migrate large objects: logical replication slot(s) exist and PostgreSQL is older than 16.4'
        USING DETAIL = 'Before PostgreSQL 16.4, a logical slot created during the '
                       'migration can start from a snapshot another slot saved, '
                       'without waiting for the migration, and decode it',
              HINT = 'Update PostgreSQL to 16.4 or later, or drop the logical '
                     'replication slots in every database of this cluster and retry';
    END IF;
    RAISE WARNING 'not migrating: logical replication slot(s) exist and PostgreSQL is older than 16.4'
      USING DETAIL = 'This call is a no-op: no large objects were migrated',
            HINT = 'Update PostgreSQL to 16.4 or later, or drop the logical '
                   'replication slots in every database of this cluster and retry';
    RETURN NULL;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM pg_catalog.pg_replication_slots
     WHERE slot_type = 'logical' AND database = current_database()
  ) INTO lr_slots;

  -- Nothing decodes this database: nothing to suppress.
  IF NOT lr_slots THEN
    RETURN false;
  END IF;

  -- Use spock only when it is fully operational: the extension is installed
  -- (pg_extension is superuser-gated, so the schema name cannot be squatted
  -- by an unprivileged user), the function exists (older spock versions lack
  -- it) and the GUC exists (the library is actually preloaded).
  spock_ready :=
       EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'spock')
   AND to_regprocedure('spock.repair_mode(boolean)') IS NOT NULL
   AND current_setting('spock.replication_repair_mode', true) IS NOT NULL;

  IF NOT spock_ready THEN
    IF strict_mode THEN
      RAISE EXCEPTION 'cannot migrate large objects: logical replication slot(s) exist'
        USING DETAIL = 'Without spock the migration DML cannot be excluded from '
                       'logical decoding, so subscribers would receive this '
                       'node-local storage relocation as ordinary row changes',
              HINT = refuse_hint;
    END IF;
    RAISE WARNING 'not migrating: logical replication slot(s) exist'
      USING DETAIL = 'This call is a no-op: no large objects were migrated',
            HINT = refuse_hint;
    RETURN NULL;
  END IF;

  -- spock.repair_mode() suppresses spock's own 'spock_output' plugin only;
  -- any other plugin decoding this database would still see the migration.
  SELECT EXISTS (
    SELECT 1 FROM pg_catalog.pg_replication_slots
     WHERE slot_type = 'logical' AND database = current_database()
       AND plugin <> 'spock_output'
  ) INTO foreign_slots;

  IF foreign_slots THEN
    IF strict_mode THEN
      RAISE EXCEPTION 'cannot migrate large objects: non-spock logical replication slot(s) exist'
        USING DETAIL = 'spock repair mode silences only the spock_output plugin; a slot '
                       'using another plugin (pgoutput, wal2json, decoderbufs, ...) would '
                       'still decode the migration and diverge from this node',
              HINT = refuse_hint;
    END IF;
    RAISE WARNING 'not migrating: non-spock logical replication slot(s) exist'
      USING DETAIL = 'This call is a no-op: no large objects were migrated',
            HINT = refuse_hint;
    RETURN NULL;
  END IF;

  IF current_setting('spock.replication_repair_mode', true) = 'off' THEN
    PERFORM spock.repair_mode(true);
    RETURN true;
  END IF;

  -- Repair mode was already on; leave it to whoever turned it on.
  RETURN false;
END;
$$ LANGUAGE plpgsql VOLATILE;

REVOKE ALL ON FUNCTION lolor._migration_guard(boolean, text) FROM PUBLIC;

CREATE FUNCTION lolor.migrate_from_native(peer_oids oid[] DEFAULT NULL)
RETURNS bigint AS $$
DECLARE
  lo_count       bigint;
  repair_enabled boolean;
  overlap        oid[];
  labelled       bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = current_user AND rolsuper) THEN
    RAISE EXCEPTION 'lolor.migrate_from_native() requires superuser privileges';
  END IF;

  PERFORM lolor._require_no_other_sessions('migrate large objects');

  SELECT count(*) INTO lo_count FROM pg_catalog.pg_largeobject_metadata;

  IF lo_count = 0 THEN
    RAISE NOTICE 'no native large objects to migrate';
    RETURN 0;
  END IF;

  -- Security labels have nowhere to live in lolor storage and, unlike
  -- comments, cannot be parked and replayed: reinstating one has to go
  -- through the label provider.  Refuse rather than discard them.
  SELECT count(*) INTO labelled
  FROM pg_catalog.pg_seclabel
  WHERE classoid = 'pg_catalog.pg_largeobject'::regclass;

  IF labelled > 0 THEN
    RAISE EXCEPTION 'cannot migrate: % large object security label(s) present', labelled
      USING DETAIL = 'lolor storage cannot represent security labels, and they '
                     'cannot be reinstated without their label provider',
            HINT = 'Remove the labels with SECURITY LABEL ... IS NULL before migrating';
  END IF;

  /* Cross-node OID collision pre-flight; see the comment on this function. */
  IF peer_oids IS NOT NULL THEN
    SELECT array_agg(m.oid ORDER BY m.oid) INTO overlap
    FROM pg_catalog.pg_largeobject_metadata m
    WHERE m.oid = ANY (peer_oids);

    IF overlap IS NOT NULL THEN
      RAISE EXCEPTION 'cannot migrate: % OID(s) are also held natively by another node',
        array_length(overlap, 1)
        USING DETAIL = format('Colliding OID(s): %s', overlap),
              HINT = 'Native OIDs are not node-encoded. Re-create the colliding objects '
                     'under fresh OIDs on one of the nodes before migrating';
    END IF;
  END IF;

  repair_enabled := lolor._migration_guard(
      false,
      'Drop the offending logical replication slots in this database and retry');

  IF repair_enabled IS NULL THEN
    RETURN -1;
  END IF;

  PERFORM lolor.migrate_storage(false);

  -- Cover exactly the migration and nothing after it.  Error paths need no
  -- cleanup: they abort the whole transaction.
  IF repair_enabled THEN
    PERFORM spock.repair_mode(false);
  END IF;

  RETURN lo_count;
END;
$$ LANGUAGE plpgsql VOLATILE;

/*
 * lolor.migrate_to_native()
 *
 * Move every large object from lolor storage back into native storage.
 *
 * Run this before dropping the extension: the drop is refused while any
 * object remains in lolor storage.  It does not require lolor to be enabled,
 * since the movement is performed directly against the catalogs and never
 * calls the renamed _orig functions.
 *
 * Failure is a hard ERROR, not a soft return: a refused migration must not
 * look like an empty one.
 */
CREATE FUNCTION lolor.migrate_to_native()
RETURNS bigint AS $$
DECLARE
  lo_count       bigint;
  repair_enabled boolean;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = current_user AND rolsuper) THEN
    RAISE EXCEPTION 'lolor.migrate_to_native() requires superuser privileges';
  END IF;

  PERFORM lolor._require_no_other_sessions('migrate large objects');

  SELECT count(*) INTO lo_count FROM lolor.pg_largeobject_metadata;

  IF lo_count = 0 THEN
    RAISE NOTICE 'no lolor large objects to migrate';
    RETURN 0;
  END IF;

  repair_enabled := lolor._migration_guard(
      true,
      'Drop the offending logical replication slots in this database and retry');

  PERFORM lolor.migrate_storage(true);

  IF repair_enabled THEN
    PERFORM spock.repair_mode(false);
  END IF;

  RETURN lo_count;
END;
$$ LANGUAGE plpgsql VOLATILE;

REVOKE ALL ON FUNCTION lolor.migrate_from_native(oid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION lolor.migrate_to_native() FROM PUBLIC;

/*
 * Native large object OIDs held by this node, for the cross-node pre-flight
 * of lolor.migrate_from_native().
 */
CREATE FUNCTION lolor.native_lo_oids()
RETURNS SETOF oid AS $$
  SELECT oid FROM pg_catalog.pg_largeobject_metadata ORDER BY oid
$$ LANGUAGE sql STABLE;

/*
 * Per-object digest of lolor storage, so that convergence across nodes can be
 * checked instead of assumed.  Compare the output on every node after
 * migrating: because the movement is hidden from replication, divergence is
 * otherwise silent until a later conflict.
 *
 * The output covers all three tables: owner, ACL and comment as they are,
 * and the pages as one hash.  Each page number goes into that hash with its
 * data, so the same bytes at a different offset do not compare equal.
 *
 * The pages are hashed in groups of 100000, and then the group hashes, so
 * that no string built here comes near the 1 GB limit on a value, whatever
 * the size of the object.
 *
 * This reads every page and is deliberately not cheap; run it as a check, not
 * on a schedule.
 */
CREATE FUNCTION lolor.digest()
RETURNS TABLE (loid oid, lomowner name, lomacl aclitem[], description text,
               npages bigint, nbytes bigint, digest text)
AS $$
  SELECT m.oid,
         pg_catalog.pg_get_userbyid(m.lomowner),
         m.lomacl,
         c.description,
         coalesce(sum(g.npages), 0)::bigint,
         coalesce(sum(g.nbytes), 0)::bigint,
         md5(coalesce(string_agg(g.grp || ':' || g.hash, ','
                                 ORDER BY g.grp), ''))
  FROM lolor.pg_largeobject_metadata m
  LEFT JOIN lolor.pg_largeobject_description c ON c.loid = m.oid
  LEFT JOIN (SELECT d.loid,
                    d.pageno / 100000 AS grp,
                    count(*) AS npages,
                    sum(length(d.data)) AS nbytes,
                    md5(string_agg(d.pageno || ':' || md5(d.data), ','
                                   ORDER BY d.pageno)) AS hash
               FROM lolor.pg_largeobject d
              GROUP BY d.loid, d.pageno / 100000) g ON g.loid = m.oid
  GROUP BY m.oid, m.lomowner, m.lomacl, c.description
  ORDER BY m.oid
$$ LANGUAGE sql STABLE;
