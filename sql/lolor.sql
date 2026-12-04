-- Basic checks
\set VERBOSITY terse
LOAD 'lolor';
SET lolor.node = 1;

CREATE EXTENSION lolor;

SELECT lo_creat(-1) AS loid \gset
SELECT lo_from_bytea(:loid, 'Example large object'); -- ERROR
BEGIN;
SELECT lo_open(:loid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, 'Example large object');
SELECT lo_close(:fd);
END;

SELECT count(*) FROM pg_largeobject;
SELECT count(*) FROM lolor.pg_largeobject;

-- Check that the LO is accessible.
BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
SELECT lo_close(:fd);
END;

-- Force the oid change for the indexes
REINDEX INDEX CONCURRENTLY lolor.pg_largeobject_pkey;
REINDEX INDEX CONCURRENTLY lolor.pg_largeobject_metadata_pkey;

BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
SELECT lo_close(:fd);
END;

--
-- lo_lseek: seek to an offset, overwrite partial content, verify result.
-- Expected: first 15 chars unchanged, next 11 replaced by '<ADDEDDATA>',
-- trailing chars from original string preserved.
--
SELECT lo_creat(-1) AS loid \gset
BEGIN;
SELECT lo_open(:loid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, '0123456789abcdefghijklmnopqrstuvwxyz');
SELECT lo_lseek(:fd, 15, 0);
SELECT lowrite(:fd, '<ADDEDDATA>');
SELECT lo_close(:fd);
END;
BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
SELECT lo_close(:fd);
END;

--
-- lo_tell: verify cursor position before and after a write.
-- Expected: position 0 before write, position 11 after writing 11 bytes;
-- content has first 11 chars overwritten by '<ADDEDDATA>'.
--
SELECT lo_creat(-1) AS loid \gset
BEGIN;
SELECT lo_open(:loid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, '0123456789abcdefghijklmnopqrstuvwxyz');
SELECT lo_lseek(:fd, 0, 0);
SELECT lo_tell(:fd);
SELECT lowrite(:fd, '<ADDEDDATA>');
SELECT lo_tell(:fd);
SELECT lo_close(:fd);
END;
BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
SELECT lo_close(:fd);
END;

--
-- lo_truncate: truncate to 10 bytes, verify only the prefix survives.
-- Expected: only "0123456789" readable after truncation.
--
SELECT lo_creat(-1) AS loid \gset
BEGIN;
SELECT lo_open(:loid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, '0123456789abcdefghijklmnopqrstuvwxyz');
SELECT lo_truncate(:fd, 10);
SELECT lo_close(:fd);
END;
BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
SELECT lo_close(:fd);
END;

SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

-- Check extension upgrade
CREATE EXTENSION lolor VERSION '1.0';
SELECT lo_creat(-1) AS loid \gset
ALTER EXTENSION lolor UPDATE TO '1.2.1';
BEGIN;
SELECT lo_open(:loid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, 'Example large object');
END;
ALTER EXTENSION lolor UPDATE TO '1.2.2';
BEGIN;
SELECT lo_open(:loid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8');
END;
-- 1.2.3 is the released version; 2.0.0 is reached from it
ALTER EXTENSION lolor UPDATE TO '1.2.3';
SELECT extversion FROM pg_extension WHERE extname = 'lolor';
ALTER EXTENSION lolor UPDATE TO '2.0.0';
SELECT extversion FROM pg_extension WHERE extname = 'lolor';
-- Verify migration functions are available after upgrade
SELECT lolor.migrate_to_native(); -- One LO object has been created before LOLOR
SELECT lolor.migrate_from_native(); -- two objects

-- Repeat conversion cycle - should see the same two objects
SELECT lolor.migrate_to_native();
SELECT lolor.migrate_from_native();

--
-- Basic checks for enable/disable routines.
--

SELECT lolor.enable(); -- ERROR
SELECT lo_from_bytea(1, 'Example large object stored in lolor LO storage');
SELECT lolor.disable();
SELECT lo_open(1, 262144); -- 'not found' ERROR
SELECT lo_from_bytea(2, 'Example large object stored in built-in LO storage');

-- We should see the object
SELECT lolor.enable();
SELECT lo_open(2, 262144); -- 'not found' ERROR
BEGIN;
SELECT lo_open(1, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8'); -- OK, see the object
END;

-- To be sure that the behaviour is repeatable
SELECT lolor.disable();
SELECT lolor.enable();

-- Check that no tails existing after the extension drop in both enabled and
-- disabled states.
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
SELECT oid, proname FROM pg_proc WHERE proname IN ('lo_open_orig',
  'lolor_lo_open');

-- DROP EXTENSION while lolor is disabled.  The drop is refused while the
-- object is still in lolor storage, whichever state lolor is in.  The
-- relation copy works against the catalogs directly, so the object can be
-- moved out while lolor is disabled, and then the drop goes through.
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'stored before disabling') AS disabled_drop_oid \gset
SELECT lolor.disable();
DROP EXTENSION lolor;
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
SELECT extname FROM pg_extension; -- check lolor removal
-- The object was migrated to native storage, not dropped with lolor's tables
SELECT convert_from(lo_get(:disabled_drop_oid), 'UTF8') AS survived_disabled_drop;
SELECT lo_unlink(:disabled_drop_oid);

--
-- Migration tests: migrate_from_native / migrate_to_native / DROP EXTENSION
--

-- Start fresh: no extension, create native LOs
SELECT lo_from_bytea(0, 'Native object number one') AS native_oid1 \gset
SELECT lo_from_bytea(0, 'Native object number two') AS native_oid2 \gset

-- Forward migration: expect native_lo_count = 2
SELECT count(*) AS native_lo_count FROM pg_catalog.pg_largeobject_metadata;

-- Install lolor and migrate native LOs into lolor storage
CREATE EXTENSION lolor;
SELECT lolor.migrate_from_native();

-- After forward migration: expect 0 native objects
SELECT count(*) AS native_after_migrate FROM pg_catalog.pg_largeobject_metadata;
SELECT count(*) AS lolor_after_migrate FROM lolor.pg_largeobject_metadata;

-- Data integrity: expect "Native object number one"
BEGIN;
SELECT lo_open(:'native_oid1'::oid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8') AS obj1_data;
SELECT lo_close(:fd);
END;

-- Data integrity: expect "Native object number two"
BEGIN;
SELECT lo_open(:'native_oid2'::oid, 262144) AS fd \gset
SELECT convert_from(loread(:fd, 1024), 'UTF8') AS obj2_data;
SELECT lo_close(:fd);
END;

-- Create an additional LO directly in lolor storage
SELECT lo_from_bytea(0, 'Created directly in lolor') AS lolor_direct_oid \gset

-- Reverse migration, then DROP EXTENSION
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

SELECT count(*) AS native_after_drop FROM pg_catalog.pg_largeobject_metadata;

-- After DROP: expect "Native object number one"
SELECT convert_from(lo_get(:'native_oid1'::oid), 'UTF8') AS obj1_after_reverse;
-- After DROP: expect "Native object number two"
SELECT convert_from(lo_get(:'native_oid2'::oid), 'UTF8') AS obj2_after_reverse;
-- After DROP: expect "Created directly in lolor"
SELECT convert_from(lo_get(:'lolor_direct_oid'::oid), 'UTF8') AS obj3_after_reverse;

-- Cleanup native LOs
SELECT lo_unlink(:'native_oid1'::oid);
SELECT lo_unlink(:'native_oid2'::oid);
SELECT lo_unlink(:'lolor_direct_oid'::oid);

CREATE EXTENSION lolor;
SELECT lolor.migrate_from_native();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- Manual migrate_to_native (not via DROP EXTENSION)
--
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'Manual reverse test') AS manual_oid \gset
SELECT lolor.migrate_to_native();
SELECT count(*) AS native_after_manual FROM pg_catalog.pg_largeobject_metadata;
SELECT count(*) AS lolor_after_manual FROM lolor.pg_largeobject_metadata;

-- After manual migration: expect "Manual reverse test"
BEGIN;
-- Disable lolor to read from native storage directly
SELECT lolor.disable();
SELECT convert_from(lo_get(:'manual_oid'::oid), 'UTF8') AS manual_data;
END;

-- Cleanup
SELECT lo_unlink(:'manual_oid'::oid);
SELECT lolor.enable();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- OID conflict detection
--

-- OID conflict: migrate_from_native should ERROR on duplicate OID
SELECT lo_from_bytea(0, 'Conflict test object') AS conflict_oid \gset
CREATE EXTENSION lolor;
-- HACK: Manually insert a row with the same OID into lolor storage
INSERT INTO lolor.pg_largeobject_metadata (oid, lomowner, lomacl)
  VALUES (:'conflict_oid', (SELECT oid FROM pg_roles WHERE rolname = current_user), NULL);
-- This should fail with OID conflict
SELECT lolor.migrate_from_native();
-- Cleanup: remove the conflicting row and drop cleanly
DELETE FROM lolor.pg_largeobject_metadata WHERE oid = :'conflict_oid';
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
SELECT lo_unlink(:'conflict_oid'::oid);

-- OID conflict: migrate_to_native should ERROR on duplicate OID
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'Lolor side object') AS conflict_oid2 \gset
-- Disable lolor to create a native LO with the same OID
SELECT lolor.disable();
SELECT lo_create(:'conflict_oid2') AS created_oid \gset
-- Verify native lo_create honored the explicit OID
SELECT :'created_oid' = :'conflict_oid2' AS oid_matches;
SELECT lolor.enable();
-- migrate_to_native should detect the collision
SELECT lolor.migrate_to_native();
-- Cleanup: remove the native duplicate, then drop cleanly
SELECT lolor.disable();
SELECT lo_unlink(:'conflict_oid2'::oid);
SELECT lolor.enable();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

-- A conflicting native object blocks the removal: the drop is refused while
-- objects remain in lolor storage, and they cannot be moved out while the
-- native duplicate exists
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'Drop conflict test') AS drop_conflict_oid \gset
SELECT lolor.disable();
-- Print a stable boolean rather than the generated OID, which varies per run
SELECT lo_create(:'drop_conflict_oid') = :'drop_conflict_oid'::oid AS native_oid_honored;
SELECT lolor.enable();
DROP EXTENSION lolor;
SELECT lolor.migrate_to_native();
-- Extension should still be installed
SELECT extname FROM pg_extension WHERE extname = 'lolor';
-- Objects should be in place
SELECT count(*) FROM lolor.pg_largeobject;
-- Resolve the conflict: remove the native duplicate, then retry
SELECT lolor.disable();
SELECT lo_unlink(:'drop_conflict_oid'::oid);
SELECT lolor.enable();
-- Now the migration and the drop go through
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- The drop guard is an object access hook, so it holds even when the event
-- trigger that restores the function names does not run.
--
CREATE EXTENSION lolor;
ALTER EVENT TRIGGER lo_on_drop_extension DISABLE;
-- Enabled with nothing stored: refused because the native functions are
-- still parked under their _orig names
DROP EXTENSION lolor;
-- Disabled with an object stored: refused on every path that reaches the
-- extension
SELECT lo_from_bytea(0, 'guarded by the drop hook') AS guarded_oid \gset
SELECT lolor.disable();
DROP EXTENSION lolor;
DROP SCHEMA lolor CASCADE;
SELECT count(*) AS extension_still_installed FROM pg_extension WHERE extname = 'lolor';
SELECT count(*) AS still_in_lolor_storage FROM lolor.pg_largeobject_metadata;
-- The escape hatch is a superuser setting and discards the objects
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT count(*) AS extension_gone FROM pg_extension WHERE extname = 'lolor';
ROLLBACK;
-- Enabled, the escape hatch cannot rename the native functions back without
-- the trigger, and says so
SELECT lolor.enable();
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT to_regprocedure('pg_catalog.lo_open_orig(oid,int4)') IS NOT NULL AS orig_left_parked;
ROLLBACK;
-- With the trigger back on it does, so the native functions work after the
-- drop and lolor can be installed again
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT count(*) AS left_parked FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace
   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%');
SELECT lo_unlink(lo_from_bytea(0, 'native again')) AS native_works;
CREATE EXTENSION lolor;
SELECT lolor.is_enabled() AS reinstalled_enabled;
ROLLBACK;
-- The native functions lolor has parked, to check each drop and disable()
-- below against
SELECT '{' || string_agg(oid::text, ',' ORDER BY oid) || '}' AS parked_oids
  FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace AND oid < 16384
   AND proname LIKE '%\_orig' \gset
SELECT cardinality(:'parked_oids'::oid[]) AS parked_count;
-- The same when DROP SCHEMA reaches the extension
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP SCHEMA lolor CASCADE;
SELECT count(*) AS extension_gone FROM pg_extension WHERE extname = 'lolor';
SELECT count(*) AS natives_back FROM pg_proc
 WHERE oid = ANY (:'parked_oids'::oid[]) AND proname NOT LIKE '%\_orig';
SELECT count(*) AS left_parked FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace
   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%');
SELECT lo_unlink(lo_from_bytea(0, 'native after DROP SCHEMA')) AS native_works;
CREATE EXTENSION lolor;
SELECT lolor.is_enabled() AS reinstalled_enabled;
ROLLBACK;
-- and when DROP OWNED BY does
BEGIN;
CREATE ROLE regress_lolor_unsafe_owner;
ALTER SCHEMA lolor OWNER TO regress_lolor_unsafe_owner;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP OWNED BY regress_lolor_unsafe_owner CASCADE;
SELECT count(*) AS extension_gone FROM pg_extension WHERE extname = 'lolor';
SELECT count(*) AS natives_back FROM pg_proc
 WHERE oid = ANY (:'parked_oids'::oid[]) AND proname NOT LIKE '%\_orig';
SELECT count(*) AS left_parked FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace
   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%');
SELECT lo_unlink(lo_from_bytea(0, 'native after DROP OWNED BY')) AS native_works;
CREATE EXTENSION lolor;
SELECT lolor.is_enabled() AS reinstalled_enabled;
ROLLBACK;
-- disable() renames a fixed list of functions back, while the unsafe drop
-- works out what to rename from the catalog.  They must restore the same
-- functions, so this fails the day the two disagree.
BEGIN;
SELECT lolor.disable();
SELECT coalesce(string_agg(oid::text, ',' ORDER BY oid), '') AS restored_by_disable
  FROM pg_proc
 WHERE oid = ANY (:'parked_oids'::oid[]) AND proname NOT LIKE '%\_orig' \gset
ROLLBACK;
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT coalesce(string_agg(oid::text, ',' ORDER BY oid), '') AS restored_by_drop
  FROM pg_proc
 WHERE oid = ANY (:'parked_oids'::oid[]) AND proname NOT LIKE '%\_orig' \gset
ROLLBACK;
SELECT :'restored_by_disable' = :'restored_by_drop' AS same_functions_restored,
       :'restored_by_disable' = trim(:'parked_oids', '{}') AS all_parked_restored;
-- A built-in function that merely ends in _orig is not one lolor parked, so
-- the drop leaves it alone
BEGIN;
ALTER FUNCTION pg_catalog.int4abs(int4) RENAME TO int4abs_orig;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT to_regprocedure('pg_catalog.int4abs_orig(int4)') IS NOT NULL AS other_orig_untouched,
       to_regprocedure('pg_catalog.int4abs(int4)') IS NULL AS other_name_not_taken;
ROLLBACK;
-- A rename that fails stops the drop, so nothing is lost and it can be
-- tried again
BEGIN;
CREATE FUNCTION pg_catalog.lolor_lo_open(oid, int4) RETURNS int4
  LANGUAGE sql AS 'SELECT 0';
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
ROLLBACK;
SELECT lolor.is_enabled() AS still_installed_and_enabled;
-- So does a role that cannot rename the built-in functions
CREATE ROLE regress_lolor_schema_owner;
BEGIN;
ALTER SCHEMA lolor OWNER TO regress_lolor_schema_owner;
SET LOCAL lolor.allow_unsafe_drop = on;
SET LOCAL ROLE regress_lolor_schema_owner;
DROP SCHEMA lolor CASCADE;
ROLLBACK;
DROP ROLE regress_lolor_schema_owner;
-- A catalog renamed halfway by hand is finished off, although lo_open() is
-- already back and lolor counts as disabled
BEGIN;
ALTER FUNCTION pg_catalog.lo_open(oid, int4) RENAME TO lolor_lo_open;
ALTER FUNCTION pg_catalog.lo_open_orig(oid, int4) RENAME TO lo_open;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT count(*) AS left_parked FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace
   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%');
ROLLBACK;
-- The same when only lolor's function was moved aside and the native name
-- is free
BEGIN;
ALTER FUNCTION pg_catalog.lo_open(oid, int4) RENAME TO lolor_lo_open;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT count(*) AS left_parked FROM pg_proc
 WHERE pronamespace = 'pg_catalog'::regnamespace
   AND (proname LIKE '%\_orig' OR proname LIKE 'lolor\_%');
SELECT to_regprocedure('pg_catalog.lo_open(oid,int4)') IS NOT NULL AS lo_open_back;
ROLLBACK;
-- and with the trigger off the warning covers that state too
ALTER EVENT TRIGGER lo_on_drop_extension DISABLE;
BEGIN;
ALTER FUNCTION pg_catalog.lo_open(oid, int4) RENAME TO lolor_lo_open;
ALTER FUNCTION pg_catalog.lo_open_orig(oid, int4) RENAME TO lo_open;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
ROLLBACK;
-- With lolor disabled, a built-in function that merely ends in _orig does not
-- set off the warning
SELECT lolor.disable();
BEGIN;
ALTER FUNCTION pg_catalog.int4abs(int4) RENAME TO int4abs_orig;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
ROLLBACK;
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;
-- Back on the supported path: migrate out by hand, then drop
SELECT lolor.enable();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
SELECT convert_from(lo_get(:guarded_oid), 'UTF8') AS migrated_out;
SELECT lo_unlink(:guarded_oid);

--
-- lo_import() and lo_export() read and write files on the server, so core
-- revokes EXECUTE on them from PUBLIC.  lolor replaces them by renaming the
-- originals out of the way, and an ACL belongs to a function rather than to a
-- name: the restriction stays on the parked original, and the replacement is
-- created with the default unless locked down explicitly, which would let any
-- database user read or overwrite server files.
--
CREATE EXTENSION lolor;
SELECT r.proname || '(' || pg_get_function_arguments(r.oid) || ')' AS func,
       EXISTS (SELECT 1 FROM aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) a
                WHERE a.grantee = 0) AS replacement_public_execute,
       EXISTS (SELECT 1 FROM aclexplode(coalesce(o.proacl, acldefault('f', o.proowner))) a
                WHERE a.grantee = 0) AS original_public_execute
FROM pg_proc r
JOIN pg_namespace n ON n.oid = r.pronamespace AND n.nspname = 'pg_catalog'
JOIN pg_proc o ON o.pronamespace = r.pronamespace
              AND o.proname = r.proname || '_orig'
              AND o.proargtypes = r.proargtypes
WHERE r.proname IN ('lo_import', 'lo_export')
ORDER BY 1;
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- lolor.node is bounded by the OID encoding, not by an independently written
-- constant: the low LOLOR_NODEID_BITS of a generated OID carry the node id, so
-- 16 does not fit and was previously accepted while encoding as node 0.
--
SET lolor.node = 16;
SET lolor.node = 15;
SET lolor.node = 1;

--
-- Permission enforcement.
--
-- Objects in lolor storage have no catalog entry, so lolor cannot use the
-- syscache-backed owner and ACL checks and reimplements them against its own
-- tables.  Exercise that path rather than assuming it matches core.
--
CREATE EXTENSION lolor;
CREATE ROLE lolor_alice;
CREATE ROLE lolor_bob;

-- Large object error messages quote the OID, which is generated and so
-- differs between runs.  Report the message with digits masked instead.
CREATE FUNCTION lolor_expect_error(cmd text) RETURNS text AS $$
BEGIN
  EXECUTE cmd;
  RETURN 'unexpectedly succeeded';
EXCEPTION WHEN OTHERS THEN
  RETURN regexp_replace(SQLERRM, '[0-9]+', 'NNN', 'g');
END
$$ LANGUAGE plpgsql;

SET ROLE lolor_alice;
SELECT lo_from_bytea(0, 'alice private data') AS alice_oid \gset
SELECT convert_from(lo_get(:alice_oid), 'UTF8') AS owner_can_read;
RESET ROLE;

-- A different role gets nothing without a grant.
SET ROLE lolor_bob;
SELECT lolor_expect_error(format('SELECT lo_get(%s)', :alice_oid)) AS read_denied;
SELECT lolor_expect_error(format('SELECT lo_open(%s, 262144)', :alice_oid)) AS open_denied;
SELECT lolor_expect_error(format('SELECT lo_put(%s, 0, ''x'')', :alice_oid)) AS write_denied;
SELECT lolor_expect_error(format('SELECT lo_unlink(%s)', :alice_oid)) AS unlink_denied;
RESET ROLE;

-- The superuser bypasses the check, as in core.
SELECT convert_from(lo_get(:alice_oid), 'UTF8') AS superuser_can_read;

-- GRANT/ALTER on a large object act on pg_largeobject_metadata, where an
-- object in lolor storage has no row.  This limitation is documented; assert
-- it so that a change in behaviour is noticed.
SELECT lolor_expect_error(
  format('GRANT SELECT ON LARGE OBJECT %s TO lolor_bob', :alice_oid)) AS grant_unsupported;
SELECT lolor_expect_error(
  format('ALTER LARGE OBJECT %s OWNER TO lolor_bob', :alice_oid)) AS alter_unsupported;

SELECT lo_unlink(:alice_oid);

--
-- Objects in lolor storage are rows in ordinary tables and cannot participate
-- in pg_shdepend, so DROP ROLE does not notice that a role still owns one.
-- lolor.check_orphans() exists to make the consequence findable.
--
SET ROLE lolor_alice;
SELECT lo_from_bytea(0, 'owned by a role about to vanish') AS orphan_oid \gset
RESET ROLE;
SELECT count(*) AS orphans_before FROM lolor.check_orphans();
DROP ROLE lolor_alice;
SELECT count(*) AS orphans_after FROM lolor.check_orphans();
SELECT lo_unlink(:orphan_oid);
SELECT count(*) AS orphans_cleared FROM lolor.check_orphans();

--
-- migrate_to_native() must leave the original owner in pg_shdepend, not the
-- user who ran the migration.  lo_create_orig() records its caller there, and
-- a raw update of lomowner afterwards does not correct it, so DROP OWNED BY
-- the migrating user would take the object with it.
--
CREATE ROLE lolor_creator SUPERUSER;
CREATE ROLE lolor_migrator SUPERUSER;
SET ROLE lolor_creator;
SELECT lo_from_bytea(0, 'owned by the creator') AS creator_oid \gset
RESET ROLE;
SET ROLE lolor_migrator;
SELECT lolor.migrate_to_native();
RESET ROLE;
SELECT pg_get_userbyid(lomowner) AS owner
  FROM pg_catalog.pg_largeobject_metadata WHERE oid = :creator_oid;
SELECT a.rolname || ':' || d.deptype::text AS shdep
  FROM pg_shdepend d JOIN pg_authid a ON a.oid = d.refobjid
 WHERE d.classid = 'pg_largeobject'::regclass AND d.objid = :creator_oid
   AND d.dbid = (SELECT oid FROM pg_database WHERE datname = current_database());
DROP OWNED BY lolor_migrator;
SELECT lolor.disable();
SELECT convert_from(lo_get(:creator_oid), 'UTF8') AS survived_drop_owned;
SELECT lo_unlink(:creator_oid);
SELECT lolor.enable();
DROP ROLE lolor_migrator;
DROP ROLE lolor_creator;

--
-- fix_orphans() must behave like REASSIGN OWNED: grants the dead owner made
-- survive with the new owner as grantor, an entry the new owner already held
-- merges into its owner entry, and only entries that still name a missing
-- role are dropped.  ACLs can only be set in native storage, so build them
-- there and migrate in.
--
CREATE ROLE lolor_dead_owner;
CREATE ROLE lolor_carol;
CREATE ROLE lolor_dave;
SELECT lolor.disable();
SET ROLE lolor_dead_owner;
SELECT lo_from_bytea(0, 'granted to bob') AS granted_oid \gset
GRANT SELECT ON LARGE OBJECT :granted_oid TO lolor_bob;
SELECT lo_from_bytea(0, 'grant chain') AS chain_oid \gset
GRANT SELECT ON LARGE OBJECT :chain_oid TO lolor_dave WITH GRANT OPTION;
SELECT lo_from_bytea(0, 'new owner already a grantee') AS merge_oid \gset
GRANT SELECT ON LARGE OBJECT :merge_oid TO lolor_carol WITH GRANT OPTION;
SELECT lo_from_bytea(0, 'mixed grant options') AS mixed_oid \gset
GRANT SELECT ON LARGE OBJECT :mixed_oid TO lolor_bob WITH GRANT OPTION;
GRANT UPDATE ON LARGE OBJECT :mixed_oid TO lolor_bob;
RESET ROLE;
SET ROLE lolor_dave;
GRANT SELECT ON LARGE OBJECT :chain_oid TO lolor_bob;
RESET ROLE;
SELECT lolor.enable();
SELECT lolor.migrate_from_native();
DROP ROLE lolor_dead_owner;
SELECT role_kind, count(*) FROM lolor.check_orphans() GROUP BY 1 ORDER BY 1;
SELECT lolor.fix_orphans('lolor_carol') AS objects_repaired;
SELECT count(*) AS orphans_left FROM lolor.check_orphans();
-- Role OIDs vary per run, so compare the rebuilt ACLs by name
SELECT CASE m.oid WHEN :granted_oid THEN 'granted' WHEN :chain_oid THEN 'chain'
                  WHEN :merge_oid THEN 'merge' ELSE 'mixed' END AS obj,
       pg_get_userbyid(m.lomowner) AS owner,
       a.grantee::regrole::text AS grantee, a.grantor::regrole::text AS grantor,
       a.privilege_type, a.is_grantable
  FROM lolor.pg_largeobject_metadata m, aclexplode(m.lomacl) a
 WHERE m.oid IN (:granted_oid, :chain_oid, :merge_oid, :mixed_oid)
 ORDER BY 1, 3, 4, 5;
-- One entry per (grantee, grantor), as GRANT and REVOKE expect: a grant
-- option that differs between privileges lives inside the entry
SELECT count(*) AS objects_with_duplicate_entries
  FROM lolor.pg_largeobject_metadata m
 WHERE m.oid IN (:granted_oid, :chain_oid, :merge_oid, :mixed_oid)
   AND cardinality(m.lomacl) <> (SELECT count(DISTINCT (a.grantee, a.grantor))
                                   FROM aclexplode(m.lomacl) a);
-- The grantee kept access and the new owner has it
SET ROLE lolor_bob;
SELECT convert_from(lo_get(:granted_oid), 'UTF8') AS bob_still_reads;
RESET ROLE;
SET ROLE lolor_carol;
SELECT convert_from(lo_get(:chain_oid), 'UTF8') AS new_owner_reads;
RESET ROLE;
SELECT lo_unlink(:granted_oid);
SELECT lo_unlink(:chain_oid);
SELECT lo_unlink(:merge_oid);
SELECT lo_unlink(:mixed_oid);
-- A role given by OID must exist: regrole does not check a bare OID
SELECT lolor_expect_error(
  'SELECT lolor.fix_orphans(''4000000000''::regrole)') AS missing_new_owner;
-- An owner who revoked their own access and granted it to a role that is
-- later dropped keeps an empty ACL, not NULL, which would mean the owner's
-- default privileges
CREATE ROLE lolor_eve;
SELECT lolor.disable();
SET ROLE lolor_carol;
SELECT lo_from_bytea(0, 'owner revoked') AS revoked_oid \gset
GRANT SELECT ON LARGE OBJECT :revoked_oid TO lolor_eve;
REVOKE ALL ON LARGE OBJECT :revoked_oid FROM lolor_carol;
RESET ROLE;
SELECT lolor.enable();
SELECT lolor.migrate_from_native();
DROP ROLE lolor_eve;
SELECT lolor.fix_orphans('lolor_carol') AS objects_repaired;
-- It is stored as one entry that grants the owner nothing: '{}' would be an
-- array with no dimensions, which the ACL code rejects
SELECT lomacl, array_ndims(lomacl) AS ndims
  FROM lolor.pg_largeobject_metadata WHERE oid = :revoked_oid;
SET ROLE lolor_carol;
SELECT lolor_expect_error(format('SELECT lo_get(%s)', :revoked_oid)) AS owner_denied;
RESET ROLE;
SELECT count(*) AS orphans_left FROM lolor.check_orphans();
SELECT lolor.fix_orphans('lolor_carol') AS objects_repaired_again;
SELECT lo_unlink(:revoked_oid);
--
-- An empty ACL read back from text, as a dump and restore does, has no
-- dimensions.  lolor treats it as empty: the owner is denied rather than
-- getting an ACL error, check_orphans() and fix_orphans() work, and
-- migrate_to_native() stores the one-dimensional form, so the native
-- functions and GRANT work on the object afterwards.
--
CREATE ROLE lolor_frank;
SELECT lolor.disable();
SET ROLE lolor_carol;
SELECT lo_from_bytea(0, 'all revoked') AS empty_oid \gset
REVOKE ALL ON LARGE OBJECT :empty_oid FROM lolor_carol;
RESET ROLE;
SET ROLE lolor_frank;
SELECT lo_from_bytea(0, 'all revoked, owner dropped') AS empty_dead_oid \gset
REVOKE ALL ON LARGE OBJECT :empty_dead_oid FROM lolor_frank;
RESET ROLE;
SELECT lolor.enable();
SELECT lolor.migrate_from_native();
UPDATE lolor.pg_largeobject_metadata SET lomacl = lomacl::text::aclitem[]
 WHERE oid IN (:empty_oid, :empty_dead_oid);
SELECT count(*) AS acls_without_dimensions FROM lolor.pg_largeobject_metadata
 WHERE oid IN (:empty_oid, :empty_dead_oid) AND array_ndims(lomacl) IS NULL;
SET ROLE lolor_carol;
SELECT lolor_expect_error(format('SELECT lo_get(%s)', :empty_oid)) AS owner_denied;
RESET ROLE;
DROP ROLE lolor_frank;
SELECT role_kind, count(*) FROM lolor.check_orphans() GROUP BY 1 ORDER BY 1;
SELECT lolor.fix_orphans('lolor_carol') AS objects_repaired;
SELECT CASE oid WHEN :empty_oid THEN 'owner kept' ELSE 'owner replaced' END AS obj,
       lomacl, array_ndims(lomacl) AS ndims
  FROM lolor.pg_largeobject_metadata
 WHERE oid IN (:empty_oid, :empty_dead_oid) ORDER BY 1;
SELECT lolor.migrate_to_native();
SELECT lolor.disable();
SELECT count(*) AS native_acls_without_dimensions
  FROM pg_catalog.pg_largeobject_metadata
 WHERE oid IN (:empty_oid, :empty_dead_oid) AND array_ndims(lomacl) IS NULL;
SET ROLE lolor_carol;
SELECT lolor_expect_error(format('SELECT lo_get(%s)', :empty_oid)) AS native_owner_denied;
RESET ROLE;
GRANT SELECT ON LARGE OBJECT :empty_oid TO lolor_carol;
SET ROLE lolor_carol;
SELECT convert_from(lo_get(:empty_oid), 'UTF8') AS native_owner_reads_after_grant;
RESET ROLE;
SELECT lo_unlink(:empty_oid);
SELECT lo_unlink(:empty_dead_oid);
SELECT lolor.enable();
DROP ROLE lolor_carol;
DROP ROLE lolor_dave;
DROP ROLE lolor_bob;
DROP FUNCTION lolor_expect_error(text);
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- 64-bit interface and page-boundary I/O.  lo_put(), lo_tell64() and
-- lo_truncate64() had no coverage.
--
CREATE EXTENSION lolor;
SELECT current_setting('block_size')::int / 4 AS loblksize \gset

-- Write straddling a page boundary, then read the fragment back.
SELECT lo_create(0) AS span_oid \gset
SELECT lo_put(:span_oid, (:loblksize - 4)::bigint, '\x4142434445464748'::bytea);
SELECT length(lo_get(:span_oid)) = :loblksize + 4 AS spans_two_pages;
SELECT count(*) = 2 AS two_data_pages FROM lolor.pg_largeobject WHERE loid = :span_oid;
SELECT encode(lo_get(:span_oid, (:loblksize - 4)::bigint, 8), 'hex') AS across_boundary;

-- lo_truncate64() extending past the end leaves a hole rather than pages.
BEGIN;
SELECT lo_open(:span_oid, x'60000'::int) AS fd \gset
SELECT lo_truncate64(:fd, (:loblksize * 4)::bigint);
SELECT lo_lseek64(:fd, 0, 2) = (:loblksize * 4)::bigint AS seek_end_matches;
SELECT lo_tell64(:fd) = (:loblksize * 4)::bigint AS tell64_matches;
SELECT lo_close(:fd);
END;
SELECT length(lo_get(:span_oid)) = :loblksize * 4 AS truncate64_extended;
SELECT count(*) < 4 AS hole_not_materialised
  FROM lolor.pg_largeobject WHERE loid = :span_oid;

-- Truncating back down releases the pages beyond the new length.
BEGIN;
SELECT lo_open(:span_oid, x'60000'::int) AS fd \gset
SELECT lo_truncate64(:fd, 10);
SELECT lo_close(:fd);
END;
SELECT length(lo_get(:span_oid)) AS len_after_shrink;
SELECT lo_unlink(:span_oid);

--
-- Subtransaction cleanup.  A descriptor opened inside an aborted
-- subtransaction must be closed by the rollback, one opened in the enclosing
-- transaction must survive it, and data written in the aborted
-- subtransaction must not persist.
--
BEGIN;
SELECT lo_from_bytea(0, 'outer') AS sub_oid \gset
SELECT lo_open(:sub_oid, x'60000'::int) AS outer_fd \gset
SAVEPOINT s1;
SELECT lo_open(:sub_oid, x'60000'::int) AS inner_fd \gset
SELECT lo_put(:sub_oid, 0, 'INNER');
ROLLBACK TO s1;
SAVEPOINT s2;
SELECT lo_tell(:inner_fd);
ROLLBACK TO s2;
SELECT lo_tell(:outer_fd) AS outer_descriptor_survives;
SELECT lo_close(:outer_fd);
COMMIT;
SELECT convert_from(lo_get(:sub_oid), 'UTF8') AS subxact_write_rolled_back;
SELECT lo_unlink(:sub_oid);

--
-- A rolled back transaction must leave no trace in lolor storage.
--
SELECT count(*) AS rows_before FROM lolor.pg_largeobject_metadata;
BEGIN;
SELECT lo_from_bytea(0, 'discarded') IS NOT NULL AS created_in_aborted_xact;
ROLLBACK;
SELECT count(*) AS rows_after FROM lolor.pg_largeobject_metadata;

--
-- Seek variants and read/write edge cases.
--
SELECT lo_from_bytea(0, '0123456789abcdef') AS seek_oid \gset
BEGIN;
SELECT lo_open(:seek_oid, x'60000'::int) AS fd \gset
SELECT lo_lseek(:fd, 4, 0) AS seek_set;
SELECT lo_lseek(:fd, 2, 1) AS seek_cur;
SELECT lo_lseek(:fd, -3, 2) AS seek_end;
SELECT lo_tell(:fd) AS tell_after_seeks;
SELECT convert_from(loread(:fd, 3), 'UTF8') AS read_tail;
-- A read at end of object returns nothing rather than failing.
SELECT length(loread(:fd, 100)) AS read_past_eof;
-- Zero-length read and empty write are both no-ops.
SELECT lo_lseek(:fd, 0, 0);
SELECT length(loread(:fd, 0)) AS zero_length_read;
SELECT lowrite(:fd, '') AS empty_write;
SELECT lo_close(:fd);
END;
SELECT length(lo_get(:seek_oid)) AS unchanged_length;
-- lo_get with a fragment length beyond the end is clamped, not an error.
SELECT convert_from(lo_get(:seek_oid, 10, 1000), 'UTF8') AS clamped_fragment;
SELECT lo_unlink(:seek_oid);

--
-- Reading a multi-page object back in chunks that do not align with the page
-- size exercises the page-assembly path in lolor_inv_read().
--
SELECT lo_from_bytea(0, repeat('abcdefgh', (:loblksize * 3 / 8))::bytea) AS multi_oid \gset
SELECT length(lo_get(:multi_oid)) = :loblksize * 3 AS three_pages_written;
SELECT count(*) AS page_rows FROM lolor.pg_largeobject WHERE loid = :multi_oid;
BEGIN;
SELECT lo_open(:multi_oid, 262144) AS fd \gset
SELECT length(loread(:fd, 1000)) AS chunk1;
SELECT length(loread(:fd, 5000)) AS chunk2;
SELECT length(loread(:fd, 100000)) AS chunk_rest;
SELECT lo_close(:fd);
END;
SELECT md5(lo_get(:multi_oid)) = md5(repeat('abcdefgh', (:loblksize * 3 / 8))::bytea)
  AS content_round_trips;
SELECT lo_unlink(:multi_oid);

--
-- Error paths.
--
SELECT lo_get(0);
SELECT lo_unlink(0);
BEGIN;
SELECT lo_open(0, 262144);
ROLLBACK;
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- An unprivileged user must not be able to wedge lolor by squatting the names
-- the state probes look for.  Matching on proname alone would make
-- is_enabled() raise "inconsistent state" and block DROP EXTENSION.
--
CREATE EXTENSION lolor;
CREATE ROLE lolor_squatter;
GRANT CREATE ON SCHEMA public TO lolor_squatter;
SET ROLE lolor_squatter;
CREATE FUNCTION public.lolor_lo_open(oid, int4) RETURNS int4
  AS 'SELECT 1' LANGUAGE sql;
CREATE FUNCTION public.lo_close_orig(int4) RETURNS int4
  AS 'SELECT 1' LANGUAGE sql;
RESET ROLE;
SELECT lolor.is_enabled() AS unaffected_by_squatting;
DROP FUNCTION public.lolor_lo_open(oid, int4);
DROP FUNCTION public.lo_close_orig(int4);
REVOKE CREATE ON SCHEMA public FROM lolor_squatter;
DROP ROLE lolor_squatter;
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- DROP SCHEMA lolor CASCADE reaches the extension by dependency cascade rather
-- than as DROP EXTENSION.  It is refused while objects remain in lolor
-- storage, and once they are migrated out the cleanup trigger must still run,
-- or pg_catalog is left without a working lo_open().
--
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'rescued from drop schema') AS rescued_oid \gset
DROP SCHEMA lolor CASCADE;
SELECT lolor.migrate_to_native();
DROP SCHEMA lolor CASCADE;
SELECT count(*) AS ext_left FROM pg_extension WHERE extname = 'lolor';
SELECT to_regprocedure('pg_catalog.lo_open(oid,int4)') IS NOT NULL AS lo_open_restored;
SELECT to_regprocedure('pg_catalog.lo_open_orig(oid,int4)') IS NULL AS no_orig_left;
SELECT convert_from(lo_get(:rescued_oid), 'UTF8') AS rescued_content;
SELECT lo_unlink(:rescued_oid);

--
--
-- DROP OWNED BY ... CASCADE for the schema's owner reaches the extension the
-- same way once ALTER SCHEMA has moved the schema to another role.  The
-- cleanup must recognise that owner too, or the drop goes through with the
-- native names still parked.
--
CREATE EXTENSION lolor;
CREATE ROLE lolor_schema_owner SUPERUSER;
ALTER SCHEMA lolor OWNER TO lolor_schema_owner;
DROP OWNED BY lolor_schema_owner CASCADE;
SELECT count(*) AS ext_left FROM pg_extension WHERE extname = 'lolor';
SELECT to_regprocedure('pg_catalog.lo_open(oid,int4)') IS NOT NULL AS lo_open_restored;
SELECT to_regprocedure('pg_catalog.lo_open_orig(oid,int4)') IS NULL AS no_orig_left;
DROP ROLE lolor_schema_owner;

--
-- The drop is refused while any of the storage tables holds rows, not only
-- while pg_largeobject_metadata does.  Emptying that table by hand leaves the
-- data pages behind, and the drop must not discard them without a word.
--
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, repeat('x', 5000)::bytea) AS orphaned_oid \gset
TRUNCATE lolor.pg_largeobject_metadata;
SELECT count(*) AS pages_left FROM lolor.pg_largeobject;
DROP EXTENSION lolor;
DROP SCHEMA lolor CASCADE;
-- The object access hook refuses it too, when the trigger does not run
ALTER EVENT TRIGGER lo_on_drop_extension DISABLE;
DROP EXTENSION lolor;
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;
SELECT count(*) AS pages_still_there FROM lolor.pg_largeobject;
-- DELETE leaves the same pages behind as TRUNCATE does
SELECT lo_from_bytea(0, 'second object') AS deleted_oid \gset
DELETE FROM lolor.pg_largeobject_metadata;
DROP EXTENSION lolor;
-- A parked comment without its object is refused the same way
DELETE FROM lolor.pg_largeobject;
INSERT INTO lolor.pg_largeobject_description VALUES (:orphaned_oid, 'comment left behind');
DROP EXTENSION lolor;
-- The escape hatch still discards whatever is left
BEGIN;
SET LOCAL lolor.allow_unsafe_drop = on;
DROP EXTENSION lolor;
SELECT count(*) AS extension_gone FROM pg_extension WHERE extname = 'lolor';
ROLLBACK;
-- With pg_largeobject_metadata detached its objects cannot be counted, so the
-- pages are not called leftovers and the hint does not say to delete them
DELETE FROM lolor.pg_largeobject_description;
SELECT lo_from_bytea(0, 'metadata detached') AS detached_oid \gset
ALTER EXTENSION lolor DROP TABLE lolor.pg_largeobject_metadata;
\set VERBOSITY default
DROP EXTENSION lolor;
\set VERBOSITY terse
ALTER EXTENSION lolor ADD TABLE lolor.pg_largeobject_metadata;
DROP EXTENSION lolor;
SELECT lo_unlink(:detached_oid);
-- With all three tables empty the drop goes through
DROP EXTENSION lolor;
SELECT count(*) AS ext_left FROM pg_extension WHERE extname = 'lolor';

--
-- Dropping lolor while its tables are replicated does not fail by itself; it
-- breaks replication afterwards, so the drop is refused until the tables are
-- taken out of the publication (or subscription, or spock replication set).
--
CREATE EXTENSION lolor;
CREATE PUBLICATION lolor_test_pub FOR TABLE lolor.pg_largeobject, lolor.pg_largeobject_metadata;
DROP EXTENSION lolor;
DROP PUBLICATION lolor_test_pub;
CREATE PUBLICATION lolor_test_pub FOR TABLES IN SCHEMA lolor;
DROP SCHEMA lolor CASCADE;
SELECT count(*) AS extension_still_installed FROM pg_extension WHERE extname = 'lolor';
-- The event trigger gives the message early; the object access hook enforces
-- it, so a disabled trigger changes nothing.
ALTER EVENT TRIGGER lo_on_drop_extension DISABLE;
DROP EXTENSION lolor;
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;
SELECT count(*) AS extension_still_installed FROM pg_extension WHERE extname = 'lolor';
DROP PUBLICATION lolor_test_pub;
-- A FOR ALL TABLES publication publishes the lolor tables without naming
-- them anywhere, so the check must see it too, from the hook as well.
CREATE PUBLICATION lolor_test_pub FOR ALL TABLES;
ALTER EVENT TRIGGER lo_on_drop_extension DISABLE;
DROP EXTENSION lolor;
ALTER EVENT TRIGGER lo_on_drop_extension ENABLE ALWAYS;
DROP PUBLICATION lolor_test_pub;
DROP EXTENSION lolor;

-- DROP SCHEMA without CASCADE is RESTRICT and cannot remove a schema that
-- still holds the extension's tables.  The cleanup must not run for a command
-- that is going to be rejected.
--
CREATE EXTENSION lolor;
SELECT lo_from_bytea(0, 'still here afterwards') AS kept_oid \gset
DROP SCHEMA lolor;
SELECT count(*) AS extension_still_installed
  FROM pg_extension WHERE extname = 'lolor';
SELECT convert_from(lo_get(:kept_oid), 'UTF8') AS object_untouched;
SELECT count(*) AS still_in_lolor_storage
  FROM lolor.pg_largeobject_metadata WHERE oid = :kept_oid;
SELECT lo_unlink(:kept_oid);
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- Fidelity of the storage relocation
--
CREATE EXTENSION lolor;
CREATE ROLE lolor_owner;
CREATE ROLE lolor_grantee;

-- A sparse object: two pages holding a 10 MB logical object.  Migration must
-- not fill the hole; the old implementation rewrote it through the LO API and
-- materialised every intervening page.
SELECT lolor.disable();
SELECT lo_create(0) AS sparse_oid \gset
BEGIN;
SELECT lo_open(:sparse_oid, x'60000'::int) AS fd \gset
SELECT lowrite(:fd, 'start');
SELECT lo_lseek64(:fd, 10000000, 0);
SELECT lowrite(:fd, 'end');
SELECT lo_close(:fd);
END;

-- An object carrying owner, ACL and a comment
SELECT lo_from_bytea(0, 'annotated object') AS annotated_oid \gset
ALTER LARGE OBJECT :annotated_oid OWNER TO lolor_owner;
GRANT SELECT ON LARGE OBJECT :annotated_oid TO lolor_grantee;
COMMENT ON LARGE OBJECT :annotated_oid IS 'kept across migration';

-- An object with no data pages at all
SELECT lo_create(0) AS empty_oid \gset

SELECT lolor.enable();
SELECT lolor.migrate_from_native();

-- Sparse object keeps its exact page count (2), not 4883
SELECT count(*) AS sparse_pages FROM lolor.pg_largeobject WHERE loid = :sparse_oid;
SELECT lo_get(:sparse_oid) IS NOT NULL AS sparse_readable;
SELECT length(lo_get(:sparse_oid)) AS sparse_length;
SELECT length(lo_get(:empty_oid)) AS empty_length;

-- Owner and ACL survive; the comment is parked for the round trip
SELECT pg_get_userbyid(lomowner) AS owner, lomacl IS NOT NULL AS has_acl
FROM lolor.pg_largeobject_metadata WHERE oid = :annotated_oid;
SELECT description FROM lolor.pg_largeobject_description WHERE loid = :annotated_oid;

-- Native side is fully cleaned up, including shared deps and comments
SELECT count(*) AS native_objs FROM pg_catalog.pg_largeobject_metadata;
SELECT count(*) AS native_shdep FROM pg_shdepend
  WHERE classid = 'pg_largeobject'::regclass
    AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database());
SELECT count(*) AS native_comments FROM pg_description
  WHERE classoid = 'pg_largeobject'::regclass;

-- Back to native storage
SELECT lolor.migrate_to_native();

-- Ownership is recorded in pg_shdepend, not merely in lomowner: a raw catalog
-- UPDATE would leave DROP ROLE unable to see the object.
SELECT pg_get_userbyid(lomowner) AS owner
FROM pg_catalog.pg_largeobject_metadata WHERE oid = :annotated_oid;
SELECT deptype, refobjid::regrole::text AS role FROM pg_shdepend
  WHERE classid = 'pg_largeobject'::regclass AND objid = :annotated_oid
    AND dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  ORDER BY deptype;
SELECT description FROM pg_description
  WHERE classoid = 'pg_largeobject'::regclass AND objoid = :annotated_oid;

-- DROP ROLE must refuse for both the owner and the ACL grantee
DROP ROLE lolor_owner;
DROP ROLE lolor_grantee;

-- Sparse object is still sparse after the round trip
SELECT count(*) AS sparse_pages_native FROM pg_catalog.pg_largeobject
  WHERE loid = :sparse_oid;

-- Comment parking table is emptied once the comments are reinstated
SELECT count(*) AS parked_left FROM lolor.pg_largeobject_description;

-- Cleanup
SELECT lolor.disable();
SELECT lo_unlink(:sparse_oid);
SELECT lo_unlink(:annotated_oid);
SELECT lo_unlink(:empty_oid);
SELECT lolor.enable();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;
DROP ROLE lolor_owner;
DROP ROLE lolor_grantee;

--
-- A parked comment must not outlive the object it describes.  Object OIDs are
-- only checked against pg_largeobject_metadata when a new one is generated, so
-- a comment left behind by lo_unlink() would be handed to whatever object next
-- took that OID.
--
CREATE EXTENSION lolor;
SELECT lolor.disable();
SELECT lo_from_bytea(0, 'has a comment') AS commented_oid \gset
COMMENT ON LARGE OBJECT :commented_oid IS 'parked then orphaned';
SELECT lolor.enable();
SELECT lolor.migrate_from_native();
SELECT count(*) AS parked FROM lolor.pg_largeobject_description
  WHERE loid = :commented_oid;

-- Unlinking must take the parked comment with it.
SELECT lo_unlink(:commented_oid);
SELECT count(*) AS parked_after_unlink FROM lolor.pg_largeobject_description
  WHERE loid = :commented_oid;

-- Re-create an object under the very same OID and send it back to native
-- storage.  It must arrive with no comment.
SELECT lo_create(:commented_oid) = :commented_oid AS oid_reused;
SELECT lolor.migrate_to_native();
SELECT count(*) AS inherited_comment FROM pg_description
  WHERE classoid = 'pg_largeobject'::regclass AND objoid = :commented_oid;
SELECT lolor.disable();
SELECT lo_unlink(:commented_oid);
SELECT lolor.enable();
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- Verification helpers.
--
-- Start from a clean slate so the counts below do not depend on what earlier
-- sections happened to leave behind.  The notices carry those counts, so they
-- are suppressed for the duration.
CREATE EXTENSION lolor;
SET client_min_messages = warning;
SELECT lolor.migrate_to_native() IS NOT NULL AS drained_to_native;
SELECT lolor.disable();
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT oid FROM pg_catalog.pg_largeobject_metadata LOOP
    PERFORM lo_unlink(r.oid);
  END LOOP;
END
$$;
SELECT lolor.enable();
RESET client_min_messages;

SELECT count(*) AS native_oids_when_empty FROM lolor.native_lo_oids();

-- Both directions report zero rather than failing when there is nothing.
SELECT lolor.migrate_to_native() AS nothing_to_move;
SELECT lolor.migrate_from_native() AS nothing_to_take;

-- digest() reports one row per object.  The OID and owner vary between runs;
-- the page count, byte count and content digest do not.
SELECT lo_from_bytea(0, 'digest one') AS d1 \gset
SELECT lo_from_bytea(0, 'digest two, longer') AS d2 \gset
SELECT npages, nbytes, digest FROM lolor.digest() ORDER BY nbytes, digest;
SELECT lo_unlink(:d1);
SELECT lo_unlink(:d2);

-- The same bytes on a different page give a different digest, and the ACL
-- and comment are reported with it.
SELECT lo_from_bytea(0, 'x') AS d1 \gset
SELECT lo_create(0) AS d2 \gset
-- A large object page is a quarter of a block: 2048 bytes on a default build.
SELECT lo_put(:d2, current_setting('block_size')::int / 4, 'x');
-- GRANT and COMMENT do not reach lolor storage; set the rows directly, as a
-- migration from native storage would.
UPDATE lolor.pg_largeobject_metadata
   SET lomacl = acldefault('L', lomowner) WHERE oid = :d2;
INSERT INTO lolor.pg_largeobject_description VALUES (:d2, 'sparse');
SELECT loid = :d2 AS is_d2,
       lomacl IS NOT DISTINCT FROM
         CASE WHEN loid = :d2
              THEN acldefault('L', lomowner::text::regrole) END AS acl_as_set,
       description, npages, nbytes
  FROM lolor.digest() ORDER BY 1;
SELECT count(DISTINCT digest) AS distinct_digests FROM lolor.digest();
SELECT lo_unlink(:d1);
SELECT lo_unlink(:d2);

-- Pages are hashed in groups of 100000; the counts add up across groups.
SELECT lo_from_bytea(0, 'first') AS d1 \gset
SELECT lo_put(:d1, 100000::bigint * (current_setting('block_size')::int / 4),
              'last');
SELECT npages, nbytes FROM lolor.digest();
SELECT lo_unlink(:d1);

-- migrate_storage() is the mechanism behind both migration functions.  Grant
-- schema access so that the function's own privileges are what is exercised
-- rather than USAGE on the schema.
CREATE ROLE lolor_nosuper;
GRANT USAGE ON SCHEMA lolor TO lolor_nosuper;
SET ROLE lolor_nosuper;
SELECT lolor.migrate_storage(true);
SELECT lolor.migrate_from_native();
SELECT lolor.migrate_to_native();
RESET ROLE;
REVOKE USAGE ON SCHEMA lolor FROM lolor_nosuper;
DROP ROLE lolor_nosuper;

-- Native OIDs are not node-encoded, so two nodes can hold different objects
-- under the same OID.  Passing the peer OIDs makes that a refusal instead of
-- silent divergence once the migration is hidden from replication.
SELECT lolor.disable();
SELECT lo_create(0) AS peer_oid \gset
SELECT lolor.enable();
SELECT lolor.migrate_from_native(peer_oids => ARRAY[:peer_oid]::oid[]);

-- Security labels cannot be represented in lolor storage and cannot be
-- reinstated without their provider, so migration refuses rather than
-- discarding them.
INSERT INTO pg_catalog.pg_seclabel (objoid, classoid, objsubid, provider, label)
VALUES (:peer_oid, 'pg_catalog.pg_largeobject'::regclass, 0, 'lolor_test', 'secret');
SELECT lolor.migrate_from_native();
DELETE FROM pg_catalog.pg_seclabel
 WHERE classoid = 'pg_catalog.pg_largeobject'::regclass AND provider = 'lolor_test';

-- With the label gone the migration proceeds.
SELECT lolor.migrate_from_native() AS migrated;
SELECT lo_unlink(:peer_oid);
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- A role can be dropped while objects that refer to it sit in lolor storage,
-- because those objects are not in pg_shdepend.  Migrating them back would
-- otherwise die inside shdepLockAndCheckObject() with "role N was concurrently
-- dropped", which also blocks DROP EXTENSION.  The migration must refuse up
-- front with a clear message instead.
--
CREATE EXTENSION lolor;
CREATE ROLE lolor_dead_owner;
CREATE ROLE lolor_dead_grantee;

-- Both objects are created in native storage and migrated in: ACLs can only
-- be set there, and this change does not touch what lolor records in
-- pg_shdepend for objects created through it.
SELECT lolor.disable();
-- Owned by a role that is about to be dropped
SET ROLE lolor_dead_owner;
SELECT lo_from_bytea(0, 'orphaned owner') AS dead_owner_oid \gset
RESET ROLE;
-- Granted to a role that is about to be dropped
SELECT lo_from_bytea(0, 'orphaned grantee') AS dead_grantee_oid \gset
GRANT SELECT ON LARGE OBJECT :dead_grantee_oid TO lolor_dead_grantee;
SELECT lolor.enable();
SELECT lolor.migrate_from_native();

DROP ROLE lolor_dead_owner;
DROP ROLE lolor_dead_grantee;

-- Migration refuses up front rather than failing mid-copy
SELECT lolor.migrate_to_native();

-- With the affected objects gone there is nothing left to refuse
SELECT lo_unlink(:dead_owner_oid);
SELECT lo_unlink(:dead_grantee_oid);
SELECT lolor.migrate_to_native();
DROP EXTENSION lolor;

--
-- A new installation runs lolor--2.0.0.sql; an existing one reaches 2.0.0
-- through the update scripts.  Both must leave the same catalog contents:
-- the same member objects, function definitions and privileges, table
-- layouts, event trigger and dump configuration.
--
CREATE FUNCTION lolor_catalog_state()
RETURNS TABLE (kind text, name text, def text) AS $$
  WITH ext AS (SELECT oid, extconfig, extcondition
                 FROM pg_extension WHERE extname = 'lolor'),
       member AS (SELECT d.classid, d.objid, d.objsubid
                    FROM pg_depend d, ext
                   WHERE d.refclassid = 'pg_extension'::regclass
                     AND d.refobjid = ext.oid AND d.deptype = 'e')
  SELECT 'member', pg_describe_object(classid, objid, objsubid), ''
    FROM member m
   -- PostgreSQL 17 also records a table's row type and its array type as
   -- members; the table rows cover them, and leaving them out keeps the
   -- counts below the same on every version.
   WHERE NOT EXISTS (SELECT FROM pg_type t
                      LEFT JOIN pg_type e ON e.oid = t.typelem
                     WHERE m.classid = 'pg_type'::regclass AND t.oid = m.objid
                       AND (t.typrelid <> 0 OR e.typrelid <> 0))
  UNION ALL
  SELECT 'function', p.oid::regprocedure::text,
         pg_get_functiondef(p.oid) || ' acl=' || coalesce(p.proacl::text, 'default')
    FROM pg_proc p JOIN member m
      ON m.classid = 'pg_proc'::regclass AND m.objid = p.oid
  UNION ALL
  SELECT 'parked native function', p.oid::regprocedure::text,
         'acl=' || coalesce(p.proacl::text, 'default')
    FROM pg_proc p
   WHERE p.pronamespace = 'pg_catalog'::regnamespace AND p.proname LIKE '%\_orig'
  UNION ALL
  SELECT 'table', c.oid::regclass::text,
         format('%s %s acl=%s', c.relkind, c.relpersistence,
                coalesce(c.relacl::text, 'default'))
    FROM pg_class c
   WHERE c.relnamespace = 'lolor'::regnamespace
  UNION ALL
  SELECT 'column', format('%s.%s', a.attrelid::regclass, a.attname),
         format('%s %s %s', a.attnum, format_type(a.atttypid, a.atttypmod),
                a.attnotnull)
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
   WHERE c.relnamespace = 'lolor'::regnamespace AND c.relkind = 'r'
     AND a.attnum > 0 AND NOT a.attisdropped
  UNION ALL
  SELECT 'index', i.indexrelid::regclass::text, pg_get_indexdef(i.indexrelid)
    FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
   WHERE c.relnamespace = 'lolor'::regnamespace
  UNION ALL
  SELECT 'constraint', format('%s.%s', co.conrelid::regclass, co.conname),
         pg_get_constraintdef(co.oid)
    FROM pg_constraint co JOIN pg_class c ON c.oid = co.conrelid
   WHERE c.relnamespace = 'lolor'::regnamespace
     -- PostgreSQL 18 also records NOT NULL here; the column rows cover it,
     -- and leaving it out keeps the counts below the same on every version.
     AND co.contype <> 'n'
  UNION ALL
  SELECT 'event trigger', t.evtname,
         format('%s %s %s %s', t.evtevent, t.evtenabled, t.evttags,
                t.evtfoid::regprocedure)
    FROM pg_event_trigger t JOIN member m
      ON m.classid = 'pg_event_trigger'::regclass AND m.objid = t.oid
  UNION ALL
  SELECT 'dump configuration', ext.extconfig::regclass[]::text,
         ext.extcondition::text
    FROM ext
$$ LANGUAGE sql;

CREATE EXTENSION lolor VERSION '1.0';
ALTER EXTENSION lolor UPDATE;
SELECT extversion FROM pg_extension WHERE extname = 'lolor';
CREATE TEMP TABLE lolor_updated AS SELECT * FROM lolor_catalog_state();
DROP EXTENSION lolor;

CREATE EXTENSION lolor;
CREATE TEMP TABLE lolor_new AS SELECT * FROM lolor_catalog_state();
DROP EXTENSION lolor;

-- Guard against a comparison of two empty sets
SELECT kind, count(*) FROM lolor_new GROUP BY kind ORDER BY kind;

-- Expect no rows: anything listed exists on one path only, or differs
SELECT 'update scripts only' AS found_in, kind, name
  FROM (SELECT * FROM lolor_updated EXCEPT SELECT * FROM lolor_new) u
UNION ALL
SELECT 'install script only', kind, name
  FROM (SELECT * FROM lolor_new EXCEPT SELECT * FROM lolor_updated) n
ORDER BY 1, 2, 3;

DROP TABLE lolor_updated, lolor_new;
DROP FUNCTION lolor_catalog_state();
