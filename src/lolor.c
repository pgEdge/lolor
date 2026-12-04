/*-------------------------------------------------------------------------
 * lolor.c
 *	  PostgreSQL definitions for Large Objects for logical replication.
 *
 * Copyright (c) 2022-2026, pgEdge, Inc.
 * Portions Copyright (c) 1996-2025, PostgreSQL Global Development Group
 * Portions Copyright (c) 1994, Regents of the University of California
 *
 * IDENTIFICATION
 *	contrib/lolor/src/lolor.c
 *
 *-------------------------------------------------------------------------
 */

#include "postgres.h"

#include "miscadmin.h"
#include "pgstat.h"
#include "fmgr.h"
#include "access/xact.h"
#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/objectaccess.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_database.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/event_trigger.h"
#include "common/string.h"
#include "commands/extension.h"
#include "executor/spi.h"
#include "nodes/parsenodes.h"
#include "nodes/value.h"
#include "nodes/print.h"
#include "storage/lmgr.h"
#include "storage/lock.h"
#include "tcop/utility.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/guc.h"
#include "utils/rel.h"
#include "utils/resowner.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"

#include "lolor.h"

PG_MODULE_MAGIC;

int32 lolor_node_id = 0;
static bool lolor_allow_unsafe_drop = false;
static bool lolor_allow_other_sessions = false;

static object_access_hook_type prev_object_access_hook = NULL;
static ProcessUtility_hook_type prev_ProcessUtility = NULL;

/*
 * The built-in large object functions that lolor parks as <name>_orig while
 * it is enabled.  This list is what "parked" means: a function counts only if
 * its OID is here, so a built-in function that merely ends in _orig, which a
 * later release of PostgreSQL could add, is never taken for one of ours.
 */
static const Oid lolor_native_lo_functions[] = {
	F_LO_OPEN,
	F_LO_CLOSE,
	F_LO_CREAT,
	F_LO_CREATE,
	F_LOREAD,
	F_LOWRITE,
	F_LO_EXPORT,
	F_LO_FROM_BYTEA,
	F_LO_GET_OID,
	F_LO_GET_OID_INT8_INT4,
	F_LO_IMPORT_TEXT,
	F_LO_IMPORT_TEXT_OID,
	F_LO_LSEEK,
	F_LO_LSEEK64,
	F_LO_PUT,
	F_LO_TELL,
	F_LO_TELL64,
	F_LO_TRUNCATE,
	F_LO_TRUNCATE64,
	F_LO_UNLINK,
};

void	_PG_init(void);
static void lolor_object_access(ObjectAccessType access, Oid classId,
								Oid objectId, int subId, void *arg);
static void lolor_check_sole_session(const char *what);
static void lolor_check_stale_function(Oid funcid, bool native);
static void lolor_check_prepared_lo_users(const char *what);
static bool lolor_try_lock_switch_exclusive(void);
static bool lolor_is_native_lo_function(Oid funcid);
static bool lolor_native_functions_parked(void);
static void lolor_unsafe_restore_native_names(void);
static void lolor_ProcessUtility(PlannedStmt *pstmt, const char *queryString,
								 bool readOnlyTree,
								 ProcessUtilityContext context,
								 ParamListInfo params,
								 QueryEnvironment *queryEnv,
								 DestReceiver *dest, QueryCompletion *qc);

/* keep Oids of the large object catalog. */
static Oid	LOLOR_LargeObjectRelationId = InvalidOid;
static Oid	LOLOR_LargeObjectLOidPNIndexId = InvalidOid;
static Oid	LOLOR_LargeObjectMetadataRelationId = InvalidOid;
static Oid	LOLOR_LargeObjectMetadataOidIndexId = InvalidOid;
static Oid	LOLOR_LargeObjectDescriptionRelationId = InvalidOid;
static Oid	LOLOR_LargeObjectDescriptionIndexId = InvalidOid;

PG_FUNCTION_INFO_V1(lolor_on_drop_extension);
PG_FUNCTION_INFO_V1(lolor_require_no_other_sessions);
PG_FUNCTION_INFO_V1(lolor_require_version_match);

/* The Makefile passes default_version from lolor.control. */
#ifndef LOLOR_VERSION
#error "LOLOR_VERSION must be defined"
#endif

static Oid
get_lobj_table_oid_extended(const char *table, bool missing_ok)
{
	Oid			reloid;
	Oid			nspoid;

	nspoid = get_namespace_oid(EXTENSION_NAME, false);
	reloid = get_relname_relid(table, nspoid);
	if (reloid == InvalidOid && !missing_ok)
		elog(ERROR, "cache lookup failed for relation %s.%s",
			 EXTENSION_NAME, table);

	return reloid;
}

static Oid
get_lobj_table_oid(const char *table)
{
	return get_lobj_table_oid_extended(table, false);
}

/*
 * Same, but returns InvalidOid when the relation is absent.
 *
 * The shared library is replaced before ALTER EXTENSION UPDATE runs, so a
 * backend can execute newer code against an older schema in which
 * lolor.pg_largeobject_description does not exist yet.  Paths reached during
 * ordinary large object activity have to tolerate that.
 */
Oid
get_LOLOR_LargeObjectDescriptionRelationIdIfExists(void)
{
	return get_lobj_table_oid_extended(LOLOR_LARGEOBJECT_DESCRIPTION, true);
}

Oid
get_LOLOR_LargeObjectRelationId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectRelationId))
		LOLOR_LargeObjectRelationId = get_lobj_table_oid(LOLOR_LARGEOBJECT_CATALOG);

	return LOLOR_LargeObjectRelationId;
}

Oid
get_LOLOR_LargeObjectLOidPNIndexId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectLOidPNIndexId))
		LOLOR_LargeObjectLOidPNIndexId = get_lobj_table_oid(LOLOR_LARGEOBJECT_PKEY);

	return LOLOR_LargeObjectLOidPNIndexId;
}

Oid
get_LOLOR_LargeObjectMetadataRelationId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectMetadataRelationId))
		LOLOR_LargeObjectMetadataRelationId = get_lobj_table_oid(LOLOR_LARGEOBJECT_METADATA);

	return LOLOR_LargeObjectMetadataRelationId;
}

Oid
get_LOLOR_LargeObjectMetadataOidIndexId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectMetadataOidIndexId))
		LOLOR_LargeObjectMetadataOidIndexId = get_lobj_table_oid(LOLOR_LARGEOBJECT_METADATA_PKEY);

	return LOLOR_LargeObjectMetadataOidIndexId;
}

/*
 * lolor.pg_largeobject_description parks COMMENT ON LARGE OBJECT text while an
 * object lives in lolor storage, where there is no catalog entry for a comment
 * to hang off.  See lolor_migrate.c.
 */
Oid
get_LOLOR_LargeObjectDescriptionRelationId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectDescriptionRelationId))
		LOLOR_LargeObjectDescriptionRelationId =
			get_lobj_table_oid(LOLOR_LARGEOBJECT_DESCRIPTION);

	return LOLOR_LargeObjectDescriptionRelationId;
}

Oid
get_LOLOR_LargeObjectDescriptionIndexId(void)
{
	if (!OidIsValid(LOLOR_LargeObjectDescriptionIndexId))
		LOLOR_LargeObjectDescriptionIndexId =
			get_lobj_table_oid(LOLOR_LARGEOBJECT_DESCRIPTION_PKEY);

	return LOLOR_LargeObjectDescriptionIndexId;
}

/*
 * Close large object descriptors at end of transaction.
 *
 * The commit-side work runs on the pre-commit events, before the commit
 * record is written, where core does its own AtEOXact_LargeObject(true).
 * After the commit record any error is a PANIC, since the transaction can no
 * longer abort; before it, an error is an ordinary abort.
 */
static void
lolor_xact_callback(XactEvent event, void *arg)
{
	switch (event)
	{
		case XACT_EVENT_PRE_COMMIT:
		case XACT_EVENT_PARALLEL_PRE_COMMIT:
		case XACT_EVENT_PRE_PREPARE:
			AtEOXact_LOLOR_LargeObject(true);
			break;
		case XACT_EVENT_ABORT:
		case XACT_EVENT_PARALLEL_ABORT:
			AtEOXact_LOLOR_LargeObject(false);
			break;
		default:
			break;
	}
}

static void
lolor_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
						 SubTransactionId parentSubid, void *arg)
{
	switch (event)
	{
		case SUBXACT_EVENT_COMMIT_SUB:
			AtEOSubXact_LOLOR_LargeObject(true, mySubid, parentSubid);
			break;
		case SUBXACT_EVENT_ABORT_SUB:
			AtEOSubXact_LOLOR_LargeObject(false, mySubid, parentSubid);
			break;
		default:
			break;
	}
}

/*
 * For the sake of performance, make it simple
 */
static void
relcache_invalidate_callback(Datum arg, Oid reloid)
{
	LOLOR_LargeObjectRelationId = InvalidOid;
	LOLOR_LargeObjectLOidPNIndexId = InvalidOid;
	LOLOR_LargeObjectMetadataRelationId = InvalidOid;
	LOLOR_LargeObjectMetadataOidIndexId = InvalidOid;
	LOLOR_LargeObjectDescriptionRelationId = InvalidOid;
	LOLOR_LargeObjectDescriptionIndexId = InvalidOid;
}

/*
 * Entry point for this module.
 */
void
_PG_init(void)
{
	/*
	 * The drop guard below is an object_access_hook.  A hook installed by a
	 * library loaded on demand exists only in the backend that loaded it, and
	 * the guard has to hold in every backend and worker, so insist on being
	 * preloaded.  This also makes a missing or broken library fail at startup
	 * rather than at the first lo_open().
	 */
	if (!process_shared_preload_libraries_in_progress)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("lolor must be loaded via \"shared_preload_libraries\"")));

	DefineCustomIntVariable("lolor.node",
							"Unique id of current node.",
							NULL,
							&lolor_node_id,
							0,
							0,
							LOLOR_MAX_NODE_ID,
							PGC_SUSET,
							0,
							NULL, NULL, NULL);

	DefineCustomBoolVariable("lolor.allow_unsafe_drop",
							 "Allows dropping lolor while it is enabled or still holds large objects.",
							 NULL,
							 &lolor_allow_unsafe_drop,
							 false,
							 PGC_SUSET,
							 0,
							 NULL, NULL, NULL);

	DefineCustomBoolVariable("lolor.allow_other_sessions",
							 "Allows CREATE EXTENSION lolor, lolor.enable(), lolor.disable(), the migrations and the drop to run while other sessions are connected.",
							 "A session that used large objects before the switch gets an error "
							 "on its next large object call and must reconnect.",
							 &lolor_allow_other_sessions,
							 false,
							 PGC_SUSET,
							 0,
							 NULL, NULL, NULL);

	/* register transaction callbacks for cleanup. */
	RegisterXactCallback(lolor_xact_callback, NULL);
	RegisterSubXactCallback(lolor_subxact_callback, NULL);

	/*
	 * Something may change object ID accidentially (REINDEX is a good example).
	 * So, it is necessary to invalidate cache of Oids.
	 */
	CacheRegisterRelcacheCallback(relcache_invalidate_callback, (Datum) 0);

	prev_object_access_hook = object_access_hook;
	object_access_hook = lolor_object_access;

	prev_ProcessUtility = ProcessUtility_hook;
	ProcessUtility_hook = lolor_ProcessUtility;
}

/*
 * lolor_ProcessUtility
 *
 *	CREATE EXTENSION lolor renames the native large object functions like
 *	lolor.enable() does, so it has the same requirement: no other session
 *	may be connected, and it must run from a client session.  The check is
 *	made here, before the command runs, since the object access hook for the
 *	extension fires before its catalog row is visible, and the install script
 *	cannot call a function that it is about to create.  An extension created
 *	as a dependency of another one (CREATE EXTENSION ... CASCADE) does not
 *	pass through here.
 */
static void
lolor_ProcessUtility(PlannedStmt *pstmt, const char *queryString,
					 bool readOnlyTree, ProcessUtilityContext context,
					 ParamListInfo params, QueryEnvironment *queryEnv,
					 DestReceiver *dest, QueryCompletion *qc)
{
	Node	   *parsetree = pstmt->utilityStmt;

	if (IsA(parsetree, CreateExtensionStmt))
	{
		CreateExtensionStmt *stmt = (CreateExtensionStmt *) parsetree;

		/* IF NOT EXISTS on an installed lolor renames nothing. */
		if (strcmp(stmt->extname, EXTENSION_NAME) == 0 &&
			!(stmt->if_not_exists &&
			  OidIsValid(get_extension_oid(EXTENSION_NAME, true))))
			lolor_check_sole_session("create the lolor extension");
	}

	if (prev_ProcessUtility)
		prev_ProcessUtility(pstmt, queryString, readOnlyTree, context,
							params, queryEnv, dest, qc);
	else
		standard_ProcessUtility(pstmt, queryString, readOnlyTree, context,
								params, queryEnv, dest, qc);
}

/*
 * lolor_extension_owner
 *
 *	Owner of the installed lolor extension, or InvalidOid when it is not
 *	installed.
 */
static Oid
lolor_extension_owner(void)
{
	Relation	rel;
	ScanKeyData skey[1];
	SysScanDesc scan;
	HeapTuple	tup;
	Oid			owner = InvalidOid;

	rel = table_open(ExtensionRelationId, AccessShareLock);

	ScanKeyInit(&skey[0],
				Anum_pg_extension_extname,
				BTEqualStrategyNumber, F_NAMEEQ,
				CStringGetDatum(EXTENSION_NAME));

	scan = systable_beginscan(rel, ExtensionNameIndexId, true, NULL, 1, skey);

	tup = systable_getnext(scan);
	if (HeapTupleIsValid(tup))
		owner = ((Form_pg_extension) GETSTRUCT(tup))->extowner;

	systable_endscan(scan);
	table_close(rel, AccessShareLock);

	return owner;
}

/*
 * lolor_namespace_oid
 *
 *	OID of the lolor schema; it exists whenever the extension does.
 */
static Oid
lolor_namespace_oid(void)
{
	return get_namespace_oid(EXTENSION_NAME, false);
}

/*
 * lolor_schema_owner
 *
 *	Owner of the lolor schema, or InvalidOid when it does not exist.  It is
 *	the extension owner unless someone ran ALTER SCHEMA lolor OWNER TO.
 */
static Oid
lolor_schema_owner(void)
{
	Oid			nspoid = get_namespace_oid(EXTENSION_NAME, true);
	HeapTuple	tup;
	Oid			owner;

	if (!OidIsValid(nspoid))
		return InvalidOid;

	tup = SearchSysCache1(NAMESPACEOID, ObjectIdGetDatum(nspoid));
	if (!HeapTupleIsValid(tup))
		return InvalidOid;
	owner = ((Form_pg_namespace) GETSTRUCT(tup))->nspowner;
	ReleaseSysCache(tup);

	return owner;
}

/*
 * lolor_installed_version
 *
 *	extversion of the installed lolor extension, or NULL when it is not
 *	installed.
 */
static char *
lolor_installed_version(void)
{
	char	   *version = NULL;
#if PG_VERSION_NUM >= 180000
	HeapTuple	tup;

	/* pg_extension has a syscache from PG18 on. */
	tup = SearchSysCache1(EXTENSIONNAME, CStringGetDatum(EXTENSION_NAME));
	if (HeapTupleIsValid(tup))
	{
		Datum		datum;
		bool		isnull;

		datum = SysCacheGetAttr(EXTENSIONNAME, tup,
								Anum_pg_extension_extversion, &isnull);
		if (!isnull)
			version = TextDatumGetCString(datum);
		ReleaseSysCache(tup);
	}
#else
	Relation	rel;
	ScanKeyData skey[1];
	SysScanDesc scan;
	HeapTuple	tup;

	rel = table_open(ExtensionRelationId, AccessShareLock);

	ScanKeyInit(&skey[0],
				Anum_pg_extension_extname,
				BTEqualStrategyNumber, F_NAMEEQ,
				CStringGetDatum(EXTENSION_NAME));

	scan = systable_beginscan(rel, ExtensionNameIndexId, true, NULL, 1, skey);

	tup = systable_getnext(scan);
	if (HeapTupleIsValid(tup))
	{
		Datum		datum;
		bool		isnull;

		datum = heap_getattr(tup, Anum_pg_extension_extversion,
							 RelationGetDescr(rel), &isnull);
		if (!isnull)
			version = TextDatumGetCString(datum);
	}

	systable_endscan(scan);
	table_close(rel, AccessShareLock);
#endif

	return version;
}

/*
 * lolor_check_version
 *
 *	Refuse an operation that changes what lolor has done to the database
 *	while the loaded library and the installed extension disagree.  Either
 *	side may be the older one: the library is upgraded before ALTER
 *	EXTENSION UPDATE runs, and the SQL of one version may rely on behaviour
 *	of its own library only.  Make them agree first.
 */
static void
lolor_check_version(const char *what)
{
	char	   *installed = lolor_installed_version();

	if (installed == NULL || strcmp(installed, LOLOR_VERSION) == 0)
		return;

	ereport(ERROR,
			(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
			 errmsg("cannot %s: the lolor library is version %s but the installed extension is version %s",
					what, LOLOR_VERSION, installed),
			 errhint("Run ALTER EXTENSION lolor UPDATE, or install the library that matches the extension.")));
}

/*
 * lolor_check_sole_session
 *
 *	Refuse unless the caller is a client session (or a standalone backend)
 *	and no other client session is connected to this database.
 *
 *	Renaming the pg_catalog large object functions cannot be made atomic for
 *	other backends: a rename keeps the function OID, so a session that has
 *	already resolved lo_open() keeps calling the previous implementation.
 *	Background workers, such as replication apply workers, do not call these
 *	functions by name and are not counted; they are refused as callers
 *	instead, because these operations are node-local.
 *
 *	The count cannot race with a connecting session.  A backend takes
 *	RowExclusiveLock on its database before it publishes its activity entry
 *	and keeps it until that entry is visible, so with AccessExclusiveLock
 *	held here a session either shows up in the count or waits until this
 *	transaction ends.  The lock is released at commit or rollback.
 *
 *	lolor.allow_other_sessions skips the count, for clusters where a
 *	management or monitoring connection is always there.  The locks and the
 *	caller check stay.  A connected session that did use large objects is
 *	then caught on its next call by lolor_check_stale_function().
 */
static void
lolor_check_sole_session(const char *what)
{
	int			ret;
	int64		others;
	bool		isnull;

	if (MyBackendType != B_BACKEND && MyBackendType != B_STANDALONE_BACKEND)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot %s from a %s",
						what, GetBackendTypeDesc(MyBackendType)),
				 errhint("Run it from a client session connected directly to this node.")));

	/* Nobody else can be connected to a standalone backend. */
	if (MyBackendType == B_STANDALONE_BACKEND)
		return;

	/*
	 * Make large object calls that arrive from now on wait for this
	 * transaction; see lolor_lock_switch().  This comes before the database
	 * lock, so that new connections are not held up while this waits.
	 *
	 * If a transaction that used large objects is still open, waiting is
	 * only useful when the other sessions are allowed: otherwise the count
	 * below refuses anyway, so refuse now rather than after the wait.  A
	 * prepared transaction can hold the lock indefinitely, so name that
	 * case instead of waiting on it.
	 */
	if (!lolor_try_lock_switch_exclusive())
	{
		lolor_check_prepared_lo_users(what);

		if (!lolor_allow_other_sessions)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_IN_USE),
					 errmsg("cannot %s while other sessions are using large objects",
							what),
					 errhint("Wait for their transactions to end, or disconnect them first.")));

		lolor_lock_switch(AccessExclusiveLock);
	}

	LockSharedObject(DatabaseRelationId, MyDatabaseId, 0, AccessExclusiveLock);

	/*
	 * The operator says the other sessions are safe.  If one of them did use
	 * large objects before the switch, lolor_check_stale_function() turns
	 * its next call into an error instead of a call to the wrong
	 * implementation.
	 */
	if (lolor_allow_other_sessions)
		return;

	/*
	 * Only client sessions are counted.  CountOtherDBBackends() would be
	 * simpler, but it counts every process in the database, walsenders and
	 * spock apply workers among them, and terminates autovacuum workers; on
	 * a spock node lolor could then never be enabled, disabled or dropped
	 * without disabling the subscriptions first.  Replication processes
	 * apply rows to the tables and do not call the renamed functions.  It
	 * also reports prepared transactions, which cannot call a function and
	 * so do not matter here.
	 *
	 * Within a transaction pg_stat_activity is read once and then retained,
	 * so an earlier look at it would hide a session that connected since.
	 */
	pgstat_clear_snapshot();

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	{
		Oid			argtypes[2] = {OIDOID, INT4OID};
		Datum		values[2];

		values[0] = ObjectIdGetDatum(MyDatabaseId);
		values[1] = Int32GetDatum(MyProcPid);

		ret = SPI_execute_with_args("SELECT count(*) FROM pg_catalog.pg_stat_activity "
									"WHERE datid = $1 "
									"AND backend_type = 'client backend' "
									"AND pid <> $2",
									2, argtypes, values, NULL, true, 1);
	}
	if (ret != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "could not count other sessions: %s",
			 SPI_result_code_string(ret));

	others = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
										 SPI_tuptable->tupdesc, 1, &isnull));
	if (isnull)
		elog(ERROR, "could not count other sessions");

	SPI_finish();

	if (others > 0)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_IN_USE),
				 errmsg("cannot %s while other sessions are connected to the database",
						what),
				 errdetail_plural("%lld other session is connected.",
								  "%lld other sessions are connected.",
								  (unsigned long) others, (long long) others),
				 errhint("Disconnect them first, or set lolor.allow_other_sessions if they "
						 "do not use large objects.")));
}

/*
 * lolor_check_prepared_lo_users
 *
 *	Refuse if a prepared transaction holds the switch lock, that is, used
 *	large objects before it was prepared.  It holds the lock until COMMIT
 *	PREPARED or ROLLBACK PREPARED, which may never come on its own.  Its
 *	locks are the ones in pg_locks without a pid.
 */
static void
lolor_check_prepared_lo_users(const char *what)
{
	Oid			argtypes[2] = {OIDOID, OIDOID};
	Datum		values[2];
	int			ret;
	int64		prepared;
	bool		isnull;

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	values[0] = ObjectIdGetDatum(MyDatabaseId);
	values[1] = ObjectIdGetDatum(F_LO_OPEN);

	ret = SPI_execute_with_args("SELECT count(*) FROM pg_catalog.pg_locks "
								"WHERE locktype = 'object' "
								"AND database = $1 "
								"AND classid = 'pg_catalog.pg_proc'::pg_catalog.regclass "
								"AND objid = $2 "
								"AND granted AND pid IS NULL",
								2, argtypes, values, NULL, true, 1);
	if (ret != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "could not look for prepared transactions: %s",
			 SPI_result_code_string(ret));

	prepared = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
										   SPI_tuptable->tupdesc, 1, &isnull));
	SPI_finish();

	if (!isnull && prepared > 0)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_IN_USE),
				 errmsg("cannot %s while a prepared transaction that used large objects is pending",
						what),
				 errhint("Finish it with COMMIT PREPARED or ROLLBACK PREPARED; pg_prepared_xacts lists them.")));
}

/*
 * lolor_lock_switch
 *
 *	The lock that orders large object calls against enable(), disable(),
 *	the migrations and the drop.  Every call of a native or lolor large
 *	object function takes it in AccessShareLock; those operations take it in
 *	AccessExclusiveLock.  So a switch waits for transactions that are using
 *	large objects, and a call that arrives during the switch waits for it to
 *	end and then sees the new names.  Sessions that never touch large
 *	objects never take it.
 *
 *	The tag is the native lo_open(), which ALTER FUNCTION ... RENAME locks
 *	the same way.
 */
void
lolor_lock_switch(LOCKMODE mode)
{
	LockDatabaseObject(ProcedureRelationId, F_LO_OPEN, 0, mode);
}

/*
 * lolor_try_lock_switch_exclusive
 *
 *	The switch lock in AccessExclusiveLock, without waiting.  Returns false
 *	if another transaction holds it.
 *
 *	ConditionalLockDatabaseObject() would do, but it only appeared in minor
 *	releases (16.10 and the matching ones of later branches), so a library
 *	built against it would not load into an older server.  This is the same
 *	thing spelled out.
 */
static bool
lolor_try_lock_switch_exclusive(void)
{
	LOCKTAG		tag;

	SET_LOCKTAG_OBJECT(tag, MyDatabaseId, ProcedureRelationId, F_LO_OPEN, 0);

	if (LockAcquire(&tag, AccessExclusiveLock, false, true) == LOCKACQUIRE_NOT_AVAIL)
		return false;

	/* As LockDatabaseObject() does: see what the holder committed. */
	AcceptInvalidationMessages();
	return true;
}

/*
 * lolor_check_stale_function
 *
 *	Refuse a call that reached a large object function through an OID the
 *	session looked up before lolor was enabled or disabled.
 *
 *	A rename keeps the OID, and libpq caches the large object function OIDs
 *	for each connection, as do cached plans.  The function's current name
 *	says whether it is still the one in use: a native function renamed to
 *	<name>_orig means lolor is enabled, and a lolor function renamed to
 *	lolor_<name> means it is disabled.  Calling either would read or write
 *	the store that is not in use, so tell the session to reconnect instead.
 *
 *	The switch lock comes first.  Taking it reads pending invalidations, so
 *	the name looked up after it is the committed one.
 *
 *	The lock belongs to the top-level transaction, not to the current
 *	subtransaction.  For a native function this check runs when an
 *	expression is set up, not on every call, and PL/pgSQL keeps a simple
 *	expression for the whole transaction.  If the lock went with a
 *	subtransaction that rolled back, such as an EXCEPTION block, a switch
 *	could commit in between and later calls through that expression would
 *	reach the old function unchecked.  Held to the end of the transaction,
 *	the lock makes the switch wait instead.
 */
static void
lolor_check_stale_function(Oid funcid, bool native)
{
	HeapTuple	tup;
	char	   *name;
	bool		stale;
	ResourceOwner save_owner = CurrentResourceOwner;

	CurrentResourceOwner = TopTransactionResourceOwner;
	PG_TRY();
	{
		lolor_lock_switch(AccessShareLock);
	}
	PG_FINALLY();
	{
		CurrentResourceOwner = save_owner;
	}
	PG_END_TRY();

	tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(funcid));
	if (!HeapTupleIsValid(tup))
		return;

	name = pstrdup(NameStr(((Form_pg_proc) GETSTRUCT(tup))->proname));
	ReleaseSysCache(tup);

	if (native)
		stale = pg_str_endswith(name, "_orig");
	else
		stale = strncmp(name, "lolor_", sizeof("lolor_") - 1) == 0;

	if (stale)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("function %s is no longer the large object implementation in use",
						name),
				 errdetail("lolor was %s after this statement or session looked up the large object functions.",
						   native ? "enabled" : "disabled"),
				 errhint("Run the statement again. If the error repeats, reconnect, since the client "
						 "or a prepared statement cached the old function; or re-create the view, "
						 "default or function that refers to it.")));

	pfree(name);
}

/*
 * lolor_check_current_call
 *
 *	lolor_check_stale_function() for lolor's own functions, called at the
 *	top of each of them.  A call from C without an FmgrInfo did not go
 *	through a cached OID and is not checked.
 */
void
lolor_check_current_call(FunctionCallInfo fcinfo)
{
	if (fcinfo->flinfo != NULL)
		lolor_check_stale_function(fcinfo->flinfo->fn_oid, false);
}

/*
 * lolor_is_native_lo_function
 *
 *	Is this one of the built-in functions that lolor parks as <name>_orig?
 */
static bool
lolor_is_native_lo_function(Oid funcid)
{
	for (int i = 0; i < lengthof(lolor_native_lo_functions); i++)
	{
		if (lolor_native_lo_functions[i] == funcid)
			return true;
	}
	return false;
}

/*
 * lolor_require_no_other_sessions(what text)
 *
 *	SQL entry point for the checks enable(), disable() and the migrations
 *	share with the drop: matching versions, a client session, and no other
 *	client session connected.  In C so that it is the loaded library, not
 *	whatever SQL is installed, that decides.
 */
Datum
lolor_require_no_other_sessions(PG_FUNCTION_ARGS)
{
	char	   *what = text_to_cstring(PG_GETARG_TEXT_PP(0));

	lolor_check_version(what);
	lolor_check_sole_session(what);

	PG_RETURN_VOID();
}

/*
 * lolor_require_version_match(what text)
 *
 *	The version check alone, for operations that do not need sole access.
 */
Datum
lolor_require_version_match(PG_FUNCTION_ARGS)
{
	lolor_check_version(text_to_cstring(PG_GETARG_TEXT_PP(0)));

	PG_RETURN_VOID();
}

/*
 * lolor_storage_table
 *
 *	Look up one of the storage tables by name.  Returns InvalidOid when the
 *	table is absent, as pg_largeobject_description is until the extension is
 *	updated, or when it does not belong to the extension: a same-named table
 *	in a squatted schema is not ours, and neither is one detached with ALTER
 *	EXTENSION DROP TABLE.
 */
static Oid
lolor_storage_table(const char *relname)
{
	Oid			nspoid;
	Oid			extoid;
	Oid			relid;

	nspoid = get_namespace_oid(EXTENSION_NAME, true);
	if (!OidIsValid(nspoid))
		return InvalidOid;

	relid = get_relname_relid(relname, nspoid);
	if (!OidIsValid(relid))
		return InvalidOid;

	extoid = get_extension_oid(EXTENSION_NAME, true);
	if (!OidIsValid(extoid) ||
		getExtensionOfObject(RelationRelationId, relid) != extoid)
		return InvalidOid;

	return relid;
}

/*
 * lolor_storage_count_rows
 *
 *	Count the rows of a storage table, or with limit > 0 stop once that many
 *	have been seen.
 *
 *	From the hook the dropper already holds AccessExclusiveLock; from the
 *	event trigger nothing is locked yet.  AccessShareLock is right for both.
 */
static int64
lolor_storage_count_rows(Oid relid, int64 limit)
{
	Relation	rel;
	SysScanDesc scan;
	int64		count = 0;

	rel = table_open(relid, AccessShareLock);
	scan = systable_beginscan(rel, InvalidOid, false, NULL, 0, NULL);
	while (HeapTupleIsValid(systable_getnext(scan)))
	{
		count++;
		if (limit > 0 && count >= limit)
			break;
	}
	systable_endscan(scan);
	table_close(rel, AccessShareLock);

	return count;
}

/*
 * lolor_storage_drop_check
 *
 *	Refuse to delete a lolor storage table while the storage holds rows.
 *
 *	The lolor tables are members of the extension, and members are deleted
 *	before the extension itself, so this is the last moment at which the
 *	contents can still be counted.
 *
 *	All three tables are looked at, whichever of them is being deleted.  The
 *	large objects are the rows of pg_largeobject_metadata, but counting only
 *	those lets the drop through once that table has been emptied by hand,
 *	and the data pages and comments left in the other two would be discarded
 *	without a word.  The order in which the tables are deleted is not ours to
 *	choose, so each deletion checks every table that is still there; the
 *	first one sees them all.
 */
static void
lolor_storage_drop_check(Oid relid)
{
	static const char *const leftovers[] = {
		LOLOR_LARGEOBJECT_CATALOG,
		LOLOR_LARGEOBJECT_DESCRIPTION
	};
	Oid			leftoids[lengthof(leftovers)];
	Oid			nspoid;
	Oid			metaoid;
	bool		ours;
	int64		count;
	int			i;

	/*
	 * Fast exit for the usual case: some table that is not ours.  This runs
	 * for every table that is dropped, so settle it with one syscache lookup
	 * before the extension membership is looked up.
	 */
	nspoid = get_namespace_oid(EXTENSION_NAME, true);
	if (!OidIsValid(nspoid) || get_rel_namespace(relid) != nspoid)
		return;

	metaoid = lolor_storage_table(LOLOR_LARGEOBJECT_METADATA);
	ours = (relid == metaoid);
	for (i = 0; i < lengthof(leftovers); i++)
	{
		leftoids[i] = lolor_storage_table(leftovers[i]);
		if (relid == leftoids[i])
			ours = true;
	}
	if (!ours)
		return;

	if (OidIsValid(metaoid))
	{
		count = lolor_storage_count_rows(metaoid, 0);
		if (count > 0)
			ereport(ERROR,
					(errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
					 errmsg_plural("cannot drop lolor storage while it holds %lld large object",
								   "cannot drop lolor storage while it holds %lld large objects",
								   (unsigned long) count, (long long) count),
					 errhint("Run lolor.migrate_to_native() first, or set lolor.allow_unsafe_drop to discard them.")));
	}

	/*
	 * No large objects were counted, but the other tables may still hold
	 * rows.  If pg_largeobject_metadata was scanned and is empty, the rows
	 * belong to no object and there is nothing lolor.migrate_to_native()
	 * could do with them.  If it was not scanned, because it is missing or
	 * was detached with ALTER EXTENSION DROP TABLE, the rows may well belong
	 * to objects, so do not call them leftovers or suggest deleting them.
	 * One row is enough to refuse, and pg_largeobject can be large, so do not
	 * count them all.
	 */
	for (i = 0; i < lengthof(leftovers); i++)
	{
		if (!OidIsValid(leftoids[i]) ||
			lolor_storage_count_rows(leftoids[i], 1) == 0)
			continue;

		if (OidIsValid(metaoid))
			ereport(ERROR,
					(errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
					 errmsg("cannot drop lolor storage while table \"%s.%s\" holds rows",
							EXTENSION_NAME, leftovers[i]),
					 errdetail("The rows belong to no large object in \"%s.%s\".",
							   EXTENSION_NAME, LOLOR_LARGEOBJECT_METADATA),
					 errhint("Delete the rows, or set lolor.allow_unsafe_drop to discard them.")));
		else
			ereport(ERROR,
					(errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
					 errmsg("cannot drop lolor storage while table \"%s.%s\" holds rows",
							EXTENSION_NAME, leftovers[i]),
					 errdetail("Table \"%s.%s\" is missing or does not belong to the extension, so the large objects could not be counted.",
							   EXTENSION_NAME, LOLOR_LARGEOBJECT_METADATA),
					 errhint("Add the table back with ALTER EXTENSION %s ADD TABLE, or set lolor.allow_unsafe_drop to discard the rows.",
							 EXTENSION_NAME)));
	}
}

/*
 * lolor_extension_drop_check
 *
 *	Refuse to delete the extension while the native large object functions
 *	are still parked under their *_orig names: the drop would take lolor's
 *	replacements with it and leave pg_catalog without any lo_open() at all.
 *	The probe is the one lolor.is_enabled() uses.
 */
static bool
lolor_orig_functions_present(void)
{
	Oid			argtypes[2] = {OIDOID, INT4OID};

	return SearchSysCacheExists3(PROCNAMEARGSNSP,
								 CStringGetDatum("lo_open_orig"),
								 PointerGetDatum(buildoidvector(argtypes, 2)),
								 ObjectIdGetDatum(PG_CATALOG_NAMESPACE));
}

static void
lolor_extension_drop_check(Oid extoid)
{
	if (extoid != get_extension_oid(EXTENSION_NAME, true))
		return;

	if (lolor_orig_functions_present())
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot drop extension \"%s\" while it is enabled",
						EXTENSION_NAME),
				 errdetail("The native large object functions are still parked under their *_orig names."),
				 errhint("Run lolor.disable() first.")));
}

/*
 * lolor_own_table
 *
 *	Is relid one of the extension's two tables?  A same-named table in a
 *	squatted schema is not.
 */
static bool
lolor_own_table(Oid relid)
{
	Oid			nspoid;
	Oid			extoid;

	nspoid = get_namespace_oid(EXTENSION_NAME, true);
	if (!OidIsValid(nspoid) ||
		(get_relname_relid(LOLOR_LARGEOBJECT_METADATA, nspoid) != relid &&
		 get_relname_relid(LOLOR_LARGEOBJECT_CATALOG, nspoid) != relid))
		return false;

	extoid = get_extension_oid(EXTENSION_NAME, true);
	return OidIsValid(extoid) &&
		getExtensionOfObject(RelationRelationId, relid) == extoid;
}

/*
 * lolor_replication_drop_check
 *
 *	Refuse to remove lolor while its tables are replicated.
 *
 *	Dropping a table out from under a publication, a subscription or a spock
 *	replication set does not fail; what fails is everything afterwards.  The
 *	other side keeps sending rows for a table this node no longer has and its
 *	apply worker errors for good, or a subscription goes with DROP OWNED BY
 *	and leaves its slot behind holding WAL.  Name the memberships and let the
 *	operator take the tables out first.
 *
 *	With spock the memberships are kept on the provider, so on a subscriber
 *	the tables show only in local_sync_status, as synchronized through a
 *	subscription; a table added to a set after the initial sync has no row
 *	there.
 *
 *	The event trigger calls this for its message, before anything is renamed;
 *	the object access hook enforces it, since the trigger can be disabled or
 *	skipped with event_triggers off.  The hook checks only tables that still
 *	belong to the extension: one detached with ALTER EXTENSION DROP TABLE
 *	drops unchecked, like the storage check.  On the hook path the cascade has
 *	already deleted dependents such as the pg_publication_rel and
 *	pg_publication_namespace rows when the table's own drop hook fires;
 *	the read-only query below runs with the statement's snapshot, which
 *	still sees rows deleted later in the same command, and finds them.
 */
static void
lolor_replication_drop_check(void)
{
	StringInfoData query;
	int			ret;
	bool		isnull;
	Datum		members;

	initStringInfo(&query);
	appendStringInfo(&query,
					 "SELECT pg_catalog.string_agg(what, ', ' ORDER BY what) FROM ("
					 " SELECT 'publication ' || pg_catalog.quote_ident(p.pubname) AS what"
					 "   FROM pg_catalog.pg_publication_rel pr"
					 "   JOIN pg_catalog.pg_publication p ON p.oid = pr.prpubid"
					 "   JOIN pg_catalog.pg_class c ON c.oid = pr.prrelid"
					 "  WHERE c.relnamespace = %u"
					 " UNION"
					 " SELECT 'publication ' || pg_catalog.quote_ident(p.pubname)"
					 "   FROM pg_catalog.pg_publication_namespace pn"
					 "   JOIN pg_catalog.pg_publication p ON p.oid = pn.pnpubid"
					 "  WHERE pn.pnnspid = %u"
					 " UNION"
					 " SELECT 'publication ' || pg_catalog.quote_ident(p.pubname)"
					 "   FROM pg_catalog.pg_publication p"
					 "  WHERE p.puballtables"
					 " UNION"
					 " SELECT 'subscription ' || pg_catalog.quote_ident(s.subname)"
					 "   FROM pg_catalog.pg_subscription_rel sr"
					 "   JOIN pg_catalog.pg_subscription s ON s.oid = sr.srsubid"
					 "   JOIN pg_catalog.pg_class c ON c.oid = sr.srrelid"
					 "  WHERE c.relnamespace = %u",
					 lolor_namespace_oid(), lolor_namespace_oid(),
					 lolor_namespace_oid());

	/* spock keeps its own catalog; look only when it is installed. */
	if (OidIsValid(get_extension_oid("spock", true)))
		appendStringInfo(&query,
						 " UNION"
						 " SELECT 'replication set ' || pg_catalog.quote_ident(rs.set_name)"
						 "   FROM spock.replication_set_table rst"
						 "   JOIN spock.replication_set rs ON rs.set_id = rst.set_id"
						 "   JOIN pg_catalog.pg_class c ON c.oid = rst.set_reloid"
						 "  WHERE c.relnamespace = %u"
						 " UNION"
						 " SELECT 'subscription ' || pg_catalog.quote_ident(s.sub_name)"
						 "   FROM spock.local_sync_status l"
						 "   JOIN spock.subscription s ON s.sub_id = l.sync_subid"
						 "  WHERE l.sync_nspname = %s",
						 lolor_namespace_oid(),
						 quote_literal_cstr(EXTENSION_NAME));

	appendStringInfoString(&query, ") x");

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	/*
	 * Must stay read-only: that keeps the statement's snapshot, which still
	 * sees membership rows the drop cascade deleted before the hook fired.
	 */
	ret = SPI_execute(query.data, true, 1);
	if (ret != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "could not look up replication memberships: %s",
			 SPI_result_code_string(ret));

	members = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc,
							1, &isnull);
	if (!isnull)
	{
		char	   *list = TextDatumGetCString(members);

		ereport(ERROR,
				(errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
				 errmsg("cannot drop lolor while its tables are replicated"),
				 errdetail("The lolor tables are part of %s.", list),
				 errhint("Remove them from the replication set, publication or subscription first; drop a FOR ALL TABLES publication.")));
	}

	SPI_finish();
	pfree(query.data);
}

/*
 * lolor_object_access
 *
 *	Guard every path that removes lolor: DROP EXTENSION, DROP SCHEMA CASCADE,
 *	DROP OWNED BY and anything else that reaches the extension by dependency.
 *
 *	The event trigger restores the native functions before the drop and
 *	makes the same checks, but an event trigger can be disabled, and the
 *	drop usually runs in a different backend from the migration that emptied
 *	lolor storage, so a flag set by the migration would not be visible to
 *	it.  Check the catalog state at the moment of deletion instead, from
 *	whichever process performs it.  lolor.allow_unsafe_drop skips every
 *	check.
 *
 *	It also sees every function call, through OAT_FUNCTION_EXECUTE: core
 *	runs the hook when an expression calling a function is set up and on
 *	every fastpath call, built-in functions included.  That is where a
 *	session calling a native large object function through a stale OID is
 *	caught; see lolor_check_stale_function().
 */
static void
lolor_object_access(ObjectAccessType access, Oid classId, Oid objectId,
					int subId, void *arg)
{
	/*
	 * A native large object function called while lolor is enabled.  The
	 * switch costs nothing for other functions.
	 */
	if (access == OAT_FUNCTION_EXECUTE &&
		lolor_is_native_lo_function(objectId))
		lolor_check_stale_function(objectId, true);

	if (access == OAT_DROP && !lolor_allow_unsafe_drop)
	{
		/* subId != 0 is a column being dropped, not the table. */
		if (classId == RelationRelationId && subId == 0)
		{
			if (lolor_own_table(objectId))
				lolor_replication_drop_check();
			lolor_storage_drop_check(objectId);
		}
		else if (classId == ExtensionRelationId)
			lolor_extension_drop_check(objectId);
	}

	/*
	 * Under lolor.allow_unsafe_drop the event trigger renames the native
	 * functions back before the drop.  If any is still parked when the
	 * extension itself goes, the trigger did not run, and nothing can be
	 * renamed from here.  Say what is left to do.
	 */
	if (access == OAT_DROP && lolor_allow_unsafe_drop &&
		classId == ExtensionRelationId &&
		objectId == get_extension_oid(EXTENSION_NAME, true) &&
		lolor_native_functions_parked())
		ereport(WARNING,
				(errmsg("lolor.allow_unsafe_drop is on: the native large object function names are not restored"),
				 errhint("Rename the pg_catalog.lo*_orig functions back by hand, or run lolor.disable() before the drop.")));

	if (prev_object_access_hook)
		prev_object_access_hook(access, classId, objectId, subId, arg);
}

/*
 * lolor_native_functions_parked
 *
 *	Is any native large object function still parked as <name>_orig?
 *
 *	lolor_orig_functions_present() probes lo_open() alone, which is the
 *	definition of "enabled".  That misses a catalog somebody repaired
 *	halfway by hand, so look at all of them here: any function in
 *	lolor_native_lo_functions whose name ends in _orig.
 *	lolor_restore_names_query uses the same test.
 */
static bool
lolor_native_functions_parked(void)
{
	for (int i = 0; i < lengthof(lolor_native_lo_functions); i++)
	{
		HeapTuple	tup;
		bool		parked;

		tup = SearchSysCache1(PROCOID,
							  ObjectIdGetDatum(lolor_native_lo_functions[i]));
		if (!HeapTupleIsValid(tup))
			continue;
		parked = pg_str_endswith(NameStr(((Form_pg_proc) GETSTRUCT(tup))->proname),
								 "_orig");
		ReleaseSysCache(tup);
		if (parked)
			return true;
	}
	return false;
}

/*
 * The statements that put the native large object functions back, in the
 * order to run them.
 *
 * A parked function is one in lolor_native_lo_functions, passed as $1, that
 * is named <name>_orig; lolor_native_functions_parked() uses the same test.
 * If a function of this extension holds <name> with the same arguments, it is
 * moved to lolor_<name> first, as disable() would leave it; it goes with the
 * extension.  Then the parked function is renamed back.  The second step
 * does not depend on the first, so that a name somebody already freed by
 * hand is filled as well, and a name held by anything else fails the rename.
 *
 * The names are rendered here, before anything is renamed.  regprocedure
 * qualifies a name exactly when an unqualified lookup would not find it,
 * which is how ALTER FUNCTION resolves it too.
 */
static const char *const lolor_restore_names_query =
"WITH parked AS ("
"  SELECT o.oid, o.proargtypes, "
"         pg_catalog.left(o.proname::pg_catalog.text, -5) AS name "
"    FROM pg_catalog.pg_proc o "
"   WHERE o.oid OPERATOR(pg_catalog.=) ANY ($1) "
"     AND pg_catalog.right(o.proname::pg_catalog.text, 5) OPERATOR(pg_catalog.=) '_orig'"
") "
"SELECT s.stmt FROM ("
"  SELECT p.oid AS parked, 1 AS step, "
"         pg_catalog.format('ALTER FUNCTION %s RENAME TO %I', "
"             l.oid::pg_catalog.regprocedure, "
"             'lolor_' OPERATOR(pg_catalog.||) p.name) AS stmt "
"    FROM parked p "
"         JOIN pg_catalog.pg_proc l "
"           ON l.pronamespace OPERATOR(pg_catalog.=) 'pg_catalog'::pg_catalog.regnamespace "
"          AND l.proname::pg_catalog.text OPERATOR(pg_catalog.=) p.name "
"          AND l.proargtypes OPERATOR(pg_catalog.=) p.proargtypes "
"         JOIN pg_catalog.pg_depend d "
"           ON d.classid OPERATOR(pg_catalog.=) 'pg_catalog.pg_proc'::pg_catalog.regclass "
"          AND d.objid OPERATOR(pg_catalog.=) l.oid "
"          AND d.refclassid OPERATOR(pg_catalog.=) 'pg_catalog.pg_extension'::pg_catalog.regclass "
"          AND d.deptype OPERATOR(pg_catalog.=) 'e' "
"         JOIN pg_catalog.pg_extension e "
"           ON e.oid OPERATOR(pg_catalog.=) d.refobjid "
"          AND e.extname OPERATOR(pg_catalog.=) '" EXTENSION_NAME "' "
"  UNION ALL "
"  SELECT p.oid, 2, "
"         pg_catalog.format('ALTER FUNCTION %s RENAME TO %I', "
"             p.oid::pg_catalog.regprocedure, p.name) "
"    FROM parked p"
") s ORDER BY s.parked, s.step";

/*
 * lolor_unsafe_restore_native_names
 *
 *	Rename the native large object functions back for a drop that runs with
 *	lolor.allow_unsafe_drop.
 *
 *	The normal drop calls lolor.disable() for this.  That is not usable
 *	here: disable() refuses on a version skew or while other sessions are
 *	connected, and this setting skips those checks.  So do the renames
 *	directly, and work them out from the catalog rather than from a list;
 *	see lolor_restore_names_query.  With nothing parked this does nothing.
 *
 *	The setting skips the safety checks, not this step: an error here stops
 *	the drop, so the database is left as it was and the drop can be tried
 *	again.  Going on would remove lolor's functions and leave pg_catalog
 *	without the native ones.
 *
 *	This is plain SPI with no procedural language, since an old installation
 *	may be in a database without plpgsql.
 */
static void
lolor_unsafe_restore_native_names(void)
{
	SPITupleTable *stmts;
	uint64		nstmts;
	uint64		i;
	Datum		elems[lengthof(lolor_native_lo_functions)];
	Oid			argtypes[1] = {OIDARRAYOID};
	Datum		values[1];

	for (int j = 0; j < lengthof(lolor_native_lo_functions); j++)
		elems[j] = ObjectIdGetDatum(lolor_native_lo_functions[j]);
	values[0] = PointerGetDatum(construct_array(elems, lengthof(elems), OIDOID,
												sizeof(Oid), true, TYPALIGN_INT));

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	if (SPI_execute_with_args(lolor_restore_names_query, 1, argtypes, values,
							  NULL, false, 0) != SPI_OK_SELECT)
		elog(ERROR, "could not list the parked functions");

	stmts = SPI_tuptable;
	nstmts = SPI_processed;
	if (nstmts == 0)
	{
		SPI_finish();
		return;
	}

	/*
	 * The built-in functions belong to the bootstrap superuser, so anyone
	 * else fails on a rename with "must be owner of function".  Say what is
	 * needed instead.
	 */
	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("must be superuser to drop lolor with lolor.allow_unsafe_drop while native large object functions are parked"),
				 errdetail("The drop renames the native large object functions in pg_catalog back.")));

	for (i = 0; i < nstmts; i++)
	{
		char	   *stmt = SPI_getvalue(stmts->vals[i], stmts->tupdesc, 1);

		if (SPI_execute(stmt, false, 0) != SPI_OK_UTILITY)
			elog(ERROR, "\"%s\" failed", stmt);
	}

	SPI_finish();

	/*
	 * The same notice disable() gives.  Here other sessions may well be
	 * connected, and theirs is the function that is about to be dropped.
	 */
	ereport(NOTICE,
			(errmsg("lolor: reconnect existing client sessions; they cache large object function OIDs")));
}

/*
 * lolor_is_being_dropped
 *
 *	Decide whether the DDL about to run will remove the lolor extension.
 *
 *	DROP EXTENSION is the obvious spelling, but the extension also goes away
 *	through DROP SCHEMA lolor CASCADE and DROP OWNED BY the extension or
 *	schema owner, which reach it by dependency cascade rather than by naming
 *	it.  Missing one is not cosmetic: the renamed pg_catalog functions would
 *	never be restored, and the drop would end in the object access hook's
 *	refusal instead of a working DROP.
 */
static bool
lolor_is_being_dropped(Node *parsetree)
{
	ListCell   *lc;

	if (IsA(parsetree, DropStmt))
	{
		DropStmt   *stmt = (DropStmt *) parsetree;

		/*
		 * DROP EXTENSION lolor and DROP SCHEMA lolor both name the object with
		 * a bare String, so one loop covers both; the extension and its schema
		 * share a name, which lolor.control enforces.
		 *
		 * Only CASCADE reaches the extension through the schema: a plain DROP
		 * SCHEMA is RESTRICT and cannot remove a schema that still holds the
		 * extension's tables.  Acting on it would demand sole access
		 * and rename the native functions back before PostgreSQL rejected the
		 * command.
		 */
		if (stmt->removeType != OBJECT_EXTENSION &&
			(stmt->removeType != OBJECT_SCHEMA ||
			 stmt->behavior != DROP_CASCADE))
			return false;

		foreach(lc, stmt->objects)
		{
			Node	   *objname = (Node *) lfirst(lc);

			if (IsA(objname, String) &&
				strcmp(strVal(objname), EXTENSION_NAME) == 0)
				return true;
		}

		return false;
	}

	if (IsA(parsetree, DropOwnedStmt))
	{
		DropOwnedStmt *stmt = (DropOwnedStmt *) parsetree;
		Oid			extowner = lolor_extension_owner();
		Oid			nspowner = lolor_schema_owner();

		if (!OidIsValid(extowner))
			return false;

		/*
		 * The extension goes with its owner.  It also goes with the schema's
		 * owner, when ALTER SCHEMA lolor OWNER TO moved the schema to another
		 * role, but only under CASCADE: a plain DROP OWNED cannot remove a
		 * schema that still holds the extension and is rejected anyway.
		 */
		foreach(lc, stmt->roles)
		{
			RoleSpec   *rolespec = lfirst_node(RoleSpec, lc);
			Oid			roleid = get_rolespec_oid(rolespec, true);

			if (roleid == extowner ||
				(OidIsValid(nspowner) && roleid == nspowner &&
				 stmt->behavior == DROP_CASCADE))
				return true;
		}

		return false;
	}

	return false;
}

/*
 * lolor_on_drop_extension
 *
 *	The install script replaces the pg_catalog large object functions by
 *	renaming the built-in ones to <funcname>_orig and creating ours under
 *	the original names.  PostgreSQL has no uninstall script, so the renames
 *	are undone here, from an event trigger on ddl_command_start, which is
 *	the only kind that still sees the command before anything is dropped.
 *
 *	Only the function names are restored.  Objects still in lolor storage
 *	are not migrated here: moving data from inside a DROP is fragile, and
 *	the object access hook refuses the drop while any remain, so the user
 *	runs lolor.migrate_to_native() first.
 */
Datum
lolor_on_drop_extension(PG_FUNCTION_ARGS)
{
	EventTriggerData *trigdata;
	int			ret;
	bool		disabled;
	bool		isnull;

	/* Make sure we are called as an event trigger */
	if (!CALLED_AS_EVENT_TRIGGER(fcinfo))
		elog(ERROR, "not fired by event trigger manager");

	trigdata = (EventTriggerData *) fcinfo->context;
	if (trigdata->parsetree == NULL)
	{
		elog(LOG, "lolor_on_drop_extension(): parsetree = NULL");
		PG_RETURN_NULL();
	}

	/*
	 * The trigger is registered for several command tags, so most invocations
	 * are for drops that have nothing to do with lolor.  Let them proceed.
	 */
	if (!lolor_is_being_dropped(trigdata->parsetree))
		PG_RETURN_NULL();

	/*
	 * lolor.allow_unsafe_drop skips the checks: the object access hook lets
	 * the extension go, and nothing is checked here either.  The native
	 * names still have to come back, or the drop leaves pg_catalog without
	 * any lo_open() and lolor cannot be installed again.  This is not
	 * limited to an enabled lolor, so that a catalog left half renamed is
	 * put right as well.
	 */
	if (lolor_allow_unsafe_drop)
	{
		lolor_unsafe_restore_native_names();
		PG_RETURN_NULL();
	}

	/*
	 * The drop runs the installed disable(), which may belong to another
	 * version than this library: an older one still has the unqualified
	 * pg_proc lookups 2.0.0 fixed.  Refuse until they agree.
	 */
	lolor_check_version("drop the lolor extension");

	/*
	 * Replication first: while the tables are replicated the migration that
	 * would empty them is refused as well, so that is the blocker to name.
	 */
	lolor_replication_drop_check();

	/*
	 * The hook refuses the drop while lolor storage holds objects, but only
	 * when the table itself is deleted, after this trigger has run.  Check it
	 * here too, with the hook's own message, so that a refused drop renames
	 * nothing and names the real blocker.
	 */
	lolor_storage_drop_check(get_LOLOR_LargeObjectMetadataRelationId());

	/*
	 * A disabled lolor renames nothing, so the rest only applies while the
	 * native functions are still parked under their _orig names.
	 */
	if (!lolor_orig_functions_present())
		PG_RETURN_NULL();

	/*
	 * disable() renames the native functions back, and has the same
	 * requirements whether the user calls it or the drop does.  Check them
	 * here, under the drop's own name, so that the refusal says what was
	 * refused.
	 */
	lolor_check_sole_session("drop the lolor extension");

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed");

	ret = SPI_execute("SELECT lolor.disable()", false, 1);
	if (ret != SPI_OK_SELECT || SPI_processed != 1)
		elog(ERROR, "lolor.disable() failed: %s", SPI_result_code_string(ret));

	disabled = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0],
										  SPI_tuptable->tupdesc, 1, &isnull));

	SPI_finish();

	/*
	 * false means disable() found nothing to do or an inconsistent state.
	 * Either way the native names are not back, and dropping now would leave
	 * pg_catalog without them.
	 */
	if (isnull || !disabled)
		ereport(ERROR,
				(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
				 errmsg("cannot drop the lolor extension: lolor.disable() did not restore the native large object functions"),
				 errhint("Check the pg_catalog.lo*_orig and pg_catalog.lolor_lo* functions and run lolor.disable() by hand.")));

	PG_RETURN_NULL();
}
