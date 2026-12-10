/*-------------------------------------------------------------------------
 *
 * datagrant.c
 *	  Management of data grants and data filters (cell-level access control).
 *
 * A data grant authorizes operations (SELECT, INSERT, UPDATE, DELETE) on
 * (column set) x (rows satisfying a predicate) of a table, for a role.  The
 * operations of one grant share its predicate; each has its own column set.
 * A data filter narrows the rows and the columns that data grants authorize
 * for SELECT (as in Oracle, filters only support SELECT).  Enforcement is switched on per table with the
 * "data_grants_only" reloption, and is done by the rewriter (see
 * rewrite/rewriteDataGrant.c).
 *
 * This is a demo: grants are registered through SQL functions instead of
 * dedicated DDL.  They are tracked in pg_depend (the table, the objects in
 * the predicate and the columns of the column lists) and pg_shdepend (the
 * grantee), so dropping any of these is blocked unless it cascades to the
 * whole grant.
 *
 * src/backend/commands/datagrant.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/catalog.h"
#include "catalog/dependency.h"
#include "catalog/indexing.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_datagrant.h"
#include "catalog/pg_datarole.h"
#include "catalog/pg_namespace.h"
#include "commands/datagrant.h"
#include "commands/identity.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "nodes/readfuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_clause.h"
#include "parser/parse_collate.h"
#include "parser/parse_node.h"
#include "parser/parse_relation.h"
#include "parser/parser.h"
#include "parser/scansup.h"
#include "rewrite/rewriteManip.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/syscache.h"


/* One operation of a privilege list, e.g. "UPDATE (phone, owner)" */
typedef struct DataGrantPriv
{
	char		cmd;			/* ACL_xxx_CHR, or DATAGRANT_CMD_ALL */
	bool		allcols;		/* no column list: all columns */
	List	   *cols;			/* column names, if !allcols */
	bool		except;			/* cols lists excluded columns */
} DataGrantPriv;

static void insert_data_grant_rows(Relation rel, List *roleids, List *privs,
								   Node *qual, const char *name, char kind);
static List *convert_priv_list(Relation rel, List *specs, bool is_filter);
static Node *analyze_data_grant_qual(Relation rel, Node *expr);
static Datum build_column_array(Relation rel, List *colnames);
static bool grant_rows_exist(Oid relid, const char *name);
static void delete_data_grant_rows(Oid relid, const char *name);
static void check_data_grant_owner(Relation rel);
static bool validate_qual_vars_walker(Node *node, Relation rel);


/*
 * CreateDataGrant -- CREATE [OR REPLACE] DATA GRANT [FILTER]
 */
void
CreateDataGrant(CreateDataGrantStmt *stmt)
{
	Relation	rel;
	List	   *privs;
	Node	   *qual;
	List	   *roleids = NIL;
	char		kind = stmt->is_filter ? DATAGRANT_KIND_FILTER :
		DATAGRANT_KIND_GRANT;

	rel = table_openrv(stmt->relation, AccessExclusiveLock);

	if (rel->rd_rel->relkind != RELKIND_RELATION)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("data grants are only supported on plain tables"),
				 errdetail("\"%s\" is not a plain table.",
						   RelationGetRelationName(rel))));
	check_data_grant_owner(rel);

	privs = convert_priv_list(rel, stmt->privs, stmt->is_filter);
	qual = analyze_data_grant_qual(rel, stmt->whereClause);

	foreach_ptr(RoleSpec, role, stmt->grantees)
	{
		Oid			roleid;

		if (role->roletype == ROLESPEC_PUBLIC)
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("PUBLIC is not a data role"),
					 errhint("Data grants are granted to data roles; create one with CREATE DATA ROLE.")));
		if (role->roletype != ROLESPEC_CSTRING)
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("data grant grantee must be a data role name")));

		roleid = GetSysCacheOid1(DATAROLENAME, Anum_pg_datarole_oid,
								 CStringGetDatum(role->rolename));
		if (!OidIsValid(roleid))
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_OBJECT),
					 errmsg("data role \"%s\" does not exist",
							role->rolename)));

		roleids = lappend_oid(roleids, roleid);
	}

	if (grant_rows_exist(RelationGetRelid(rel), stmt->grantname))
	{
		if (!stmt->replace)
			ereport(ERROR,
					(errcode(ERRCODE_DUPLICATE_OBJECT),
					 errmsg("data grant \"%s\" for table \"%s\" already exists",
							stmt->grantname,
							RelationGetRelationName(rel))));
		delete_data_grant_rows(RelationGetRelid(rel), stmt->grantname);
	}

	insert_data_grant_rows(rel, roleids, privs, qual, stmt->grantname, kind);

	/* Invalidate plans and rewritten queries that depend on the table */
	CacheInvalidateRelcache(rel);

	table_close(rel, NoLock);
}

/*
 * DropDataGrant -- DROP DATA GRANT [IF EXISTS] name ON table
 */
void
DropDataGrant(DropDataGrantStmt *stmt)
{
	Relation	rel;

	rel = table_openrv(stmt->relation, AccessExclusiveLock);
	check_data_grant_owner(rel);

	if (!grant_rows_exist(RelationGetRelid(rel), stmt->grantname))
	{
		if (!stmt->missing_ok)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_OBJECT),
					 errmsg("data grant \"%s\" for table \"%s\" does not exist",
							stmt->grantname,
							RelationGetRelationName(rel))));
		ereport(NOTICE,
				(errmsg("data grant \"%s\" for table \"%s\" does not exist, skipping",
						stmt->grantname, RelationGetRelationName(rel))));
	}
	else
		delete_data_grant_rows(RelationGetRelid(rel), stmt->grantname);

	CacheInvalidateRelcache(rel);

	table_close(rel, NoLock);
}

/*
 * is_column_authorized(col [, op])
 *
 * The rewriter replaces every call whose argument is a column of a table
 * in the query by the cell's authorization condition.  Reaching here means
 * the argument was something else.
 */
Datum
is_column_authorized(PG_FUNCTION_ARGS)
{
	ereport(ERROR,
			(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
			 errmsg("argument of is_column_authorized must be a column of a table referenced directly in the query")));
	PG_RETURN_NULL();			/* keep compiler quiet */
}

Datum
is_column_authorized_op(PG_FUNCTION_ARGS)
{
	return is_column_authorized(fcinfo);
}

/*
 * pg_datagrant_unreadable(colname, dummy)
 *
 * Planted by the rewriter in the SET expressions of an UPDATE, in place of
 * a cell the user cannot read: computing a new value from a masked cell
 * would overwrite data with a NULL that only stands for "not readable".
 */
Datum
pg_datagrant_unreadable(PG_FUNCTION_ARGS)
{
	ereport(ERROR,
			(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
			 errmsg("new value depends on a cell of column %s that is not readable under data grants",
					PG_ARGISNULL(0) ? "?" :
					text_to_cstring(PG_GETARG_TEXT_PP(0))),
			 errhint("Add \"is_column_authorized(column)\" to the WHERE clause to skip such rows.")));
	PG_RETURN_NULL();			/* keep compiler quiet */
}


/*
 * Store a grant (one row per grantee and operation) or a filter.
 *
 * The first row inserted stands for the whole grant: it carries all the
 * dependencies, and the other rows depend on it internally, so deleting
 * the anchor deletes the whole grant.
 */
static void
insert_data_grant_rows(Relation rel, List *roleids, List *privs, Node *qual,
					   const char *name, char kind)
{
	Oid			relid = RelationGetRelid(rel);
	Relation	catrel;
	NameData	namedata;
	Bitmapset  *listcols = NULL;
	Oid			anchoroid = InvalidOid;
	bool		anchor = false;
	int			x;
	ListCell   *lc;

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);

	namestrcpy(&namedata, name);

	/*
	 * The columns named in the column lists, unioned over the operations.
	 * They become dependencies of the grant, so dropping them is blocked.
	 */
	foreach(lc, privs)
	{
		DataGrantPriv *priv = (DataGrantPriv *) lfirst(lc);

		foreach_ptr(char, colname, priv->cols)
		{
			AttrNumber	attnum = get_attnum(relid, colname);

			/* invalid names are reported by build_column_array below */
			if (attnum > 0)
				listcols = bms_add_member(listcols, attnum);
		}
	}

	foreach_oid(roleid, roleids)
	{
		foreach(lc, privs)
		{
			DataGrantPriv *priv = (DataGrantPriv *) lfirst(lc);
			Datum		values[Natts_pg_datagrant];
			bool		nulls[Natts_pg_datagrant];
			HeapTuple	tup;
			ObjectAddress myself;

			memset(nulls, false, sizeof(nulls));
			values[Anum_pg_datagrant_oid - 1] =
				ObjectIdGetDatum(GetNewOidWithIndex(catrel, DataGrantOidIndexId,
													Anum_pg_datagrant_oid));
			values[Anum_pg_datagrant_dgname - 1] = NameGetDatum(&namedata);
			values[Anum_pg_datagrant_dgrelid - 1] = ObjectIdGetDatum(relid);
			values[Anum_pg_datagrant_dgkind - 1] = CharGetDatum(kind);
			values[Anum_pg_datagrant_dgcmd - 1] = CharGetDatum(priv->cmd);
			values[Anum_pg_datagrant_dgrole - 1] = ObjectIdGetDatum(roleid);
			values[Anum_pg_datagrant_dgexcept - 1] = BoolGetDatum(priv->except);

			if (priv->allcols)
				nulls[Anum_pg_datagrant_dgcols - 1] = true;
			else
				values[Anum_pg_datagrant_dgcols - 1] =
					build_column_array(rel, priv->cols);

			if (qual != NULL)
				values[Anum_pg_datagrant_dgqual - 1] =
					CStringGetTextDatum(nodeToString(qual));
			else
				nulls[Anum_pg_datagrant_dgqual - 1] = true;

			tup = heap_form_tuple(RelationGetDescr(catrel), values, nulls);
			CatalogTupleInsert(catrel, tup);
			heap_freetuple(tup);

			myself.classId = DataGrantRelationId;
			myself.objectId = DatumGetObjectId(values[Anum_pg_datagrant_oid - 1]);
			myself.objectSubId = 0;

			if (!anchor)
			{
				ObjectAddress target;

				anchor = true;
				anchoroid = myself.objectId;

				/* the table: dropping it drops the grant */
				ObjectAddressSet(target, RelationRelationId, relid);
				recordDependencyOn(&myself, &target, DEPENDENCY_AUTO);

				/* the columns of the column lists */
				x = -1;
				while ((x = bms_next_member(listcols, x)) >= 0)
				{
					ObjectAddressSubSet(target, RelationRelationId, relid, x);
					recordDependencyOn(&myself, &target, DEPENDENCY_NORMAL);
				}

				/* the objects the predicate refers to */
				if (qual != NULL)
					recordDependencyOnSingleRelExpr(&myself, qual, relid,
													DEPENDENCY_NORMAL,
													DEPENDENCY_NORMAL, false);
			}
			else
			{
				ObjectAddress front;

				ObjectAddressSet(front, DataGrantRelationId, anchoroid);
				recordDependencyOn(&myself, &front, DEPENDENCY_INTERNAL);
			}
		}
	}

	/* every grantee depends on the anchor row */
	if (anchor)
	{
		ObjectAddress front;
		ObjectAddress target;

		ObjectAddressSet(front, DataGrantRelationId, anchoroid);
		foreach_oid(roleid, roleids)
		{
			ObjectAddressSet(target, DataRoleRelationId, roleid);
			recordDependencyOn(&front, &target, DEPENDENCY_NORMAL);
		}
	}

	table_close(catrel, RowExclusiveLock);
}

/*
 * Convert the parsed privilege list to the internal form, validating it
 * against the table definition.
 */
static List *
convert_priv_list(Relation rel, List *specs, bool is_filter)
{
	List	   *result = NIL;
	ListCell   *cl;
	bool		seen[256] = {false};

	(void) rel;					/* column names are checked when stored */

	foreach_ptr(DataGrantPrivSpec, spec, specs)
	{
		DataGrantPriv *priv;
		char		cmd;

		if (pg_strcasecmp(spec->priv_name, "SELECT") == 0)
			cmd = ACL_SELECT_CHR;
		else if (pg_strcasecmp(spec->priv_name, "INSERT") == 0)
			cmd = ACL_INSERT_CHR;
		else if (pg_strcasecmp(spec->priv_name, "UPDATE") == 0)
			cmd = ACL_UPDATE_CHR;
		else if (pg_strcasecmp(spec->priv_name, "DELETE") == 0)
			cmd = ACL_DELETE_CHR;
		else
			elog(ERROR, "unrecognized privilege \"%s\"", spec->priv_name);

		if (is_filter)
		{
			if (cmd != ACL_SELECT_CHR)
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("a data grant filter supports only SELECT")));
			if (spec->except)
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("a data grant filter lists the columns to keep, not to exclude")));
		}
		else
		{
			if (seen[(unsigned char) cmd])
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("privilege \"%s\" listed more than once",
								spec->priv_name)));
			seen[(unsigned char) cmd] = true;

			if (cmd == ACL_DELETE_CHR && spec->cols_given)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("DELETE cannot have a column list"),
						 errdetail("Deleting is a row-level operation.")));

			if (spec->cols_given && spec->cols == NIL)
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("empty column list")));
		}

		priv = palloc0(sizeof(DataGrantPriv));
		priv->cmd = is_filter ? DATAGRANT_CMD_ALL : cmd;
		priv->allcols = !spec->cols_given;
		foreach(cl, spec->cols)
			priv->cols = lappend(priv->cols,
								 pstrdup(strVal(lfirst_node(String, cl))));
		priv->except = is_filter ? false : spec->except;
		result = lappend(result, priv);
	}

	if (is_filter && list_length(result) != 1)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("a data grant filter must have exactly one SELECT privilege")));

	return result;
}

/*
 * Analyze a predicate parsed by the grammar, in the scope of "rel".
 *
 * The predicate is a policy: it is evaluated on the raw (unmasked) values.
 * Sub-queries are rejected to avoid recursion between policies (cross-table
 * grants are a separate feature); volatile functions are rejected because
 * the row condition and the per-column conditions are evaluated separately
 * and must agree on every row.
 */
static Node *
analyze_data_grant_qual(Relation rel, Node *expr)
{
	ParseState *pstate;
	ParseNamespaceItem *nsitem;
	Node	   *qual;

	if (expr == NULL)
		return NULL;

	pstate = make_parsestate(NULL);
	nsitem = addRangeTableEntryForRelation(pstate, rel, AccessShareLock,
										   NULL, false, false);
	addNSItemToQuery(pstate, nsitem, false, true, true);

	qual = transformWhereClause(pstate, expr, EXPR_KIND_POLICY,
								"DATA GRANT");
	assign_expr_collations(pstate, qual);

	if (checkExprHasSubLink(qual))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("data grant predicate must not contain sub-queries")));
	if (contain_volatile_functions(qual))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
				 errmsg("data grant predicate must not contain volatile functions")));

	free_parsestate(pstate);
	return qual;
}

/*
 * Convert a list of column names into a sorted int2[] of attnums.
 */
static Datum
build_column_array(Relation rel, List *colnames)
{
	Bitmapset  *cols = NULL;
	Datum	   *attnums;
	int			n = 0;
	int			x;
	ListCell   *lc;

	foreach(lc, colnames)
	{
		char	   *colname = (char *) lfirst(lc);
		AttrNumber	attnum;

		attnum = get_attnum(RelationGetRelid(rel), colname);
		if (attnum == InvalidAttrNumber)
			ereport(ERROR,
					(errcode(ERRCODE_UNDEFINED_COLUMN),
					 errmsg("column \"%s\" of relation \"%s\" does not exist",
							colname, RelationGetRelationName(rel))));
		if (attnum < 0)
			ereport(ERROR,
					(errcode(ERRCODE_INVALID_COLUMN_REFERENCE),
					 errmsg("system column \"%s\" cannot be used in a data grant",
							colname)));
		cols = bms_add_member(cols, attnum);
	}

	attnums = palloc(sizeof(Datum) * Max(bms_num_members(cols), 1));
	x = -1;
	while ((x = bms_next_member(cols, x)) >= 0)
		attnums[n++] = Int16GetDatum((int16) x);

	return PointerGetDatum(construct_array_builtin(attnums, n, INT2OID));
}

/*
 * Does the table have rows (any operation, any grantee) for this name?
 */
static bool
grant_rows_exist(Oid relid, const char *name)
{
	Relation	catrel;
	ScanKeyData skey[2];
	SysScanDesc scan;
	bool		result;

	catrel = table_open(DataGrantRelationId, AccessShareLock);
	ScanKeyInit(&skey[0], Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&skey[1], Anum_pg_datagrant_dgname, BTEqualStrategyNumber,
				F_NAMEEQ, CStringGetDatum(name));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 2, skey);
	result = HeapTupleIsValid(systable_getnext(scan));
	systable_endscan(scan);
	table_close(catrel, AccessShareLock);

	return result;
}

/*
 * Delete all rows of one grant or filter, with their dependencies.
 */
static void
delete_data_grant_rows(Oid relid, const char *name)
{
	Relation	catrel;
	ScanKeyData skey[2];
	SysScanDesc scan;
	HeapTuple	tup;
	ObjectAddresses *objects = new_object_addresses();

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);
	ScanKeyInit(&skey[0], Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&skey[1], Anum_pg_datagrant_dgname, BTEqualStrategyNumber,
				F_NAMEEQ, CStringGetDatum(name));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 2, skey);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		ObjectAddress object;

		ObjectAddressSet(object, DataGrantRelationId,
						 ((Form_pg_datagrant) GETSTRUCT(tup))->oid);
		add_exact_object_address(&object, objects);
	}
	systable_endscan(scan);
	table_close(catrel, RowExclusiveLock);

	performMultipleDeletions(objects, DROP_RESTRICT, 0);
	free_object_addresses(objects);
	CommandCounterIncrement();
}

static void
check_data_grant_owner(Relation rel)
{
	if (!object_ownercheck(RelationRelationId, RelationGetRelid(rel),
						   GetUserId()))
		aclcheck_error(ACLCHECK_NOT_OWNER,
					   get_relkind_objtype(rel->rd_rel->relkind),
					   RelationGetRelationName(rel));
}

/*
 * RemoveDataGrantById -- delete one pg_datagrant row, called by the
 * dependency machinery (doDeletion).  Dropping the anchor row of a grant
 * also drops the other rows, through their internal dependencies.
 */
void
RemoveDataGrantById(Oid grantoid)
{
	Relation	catrel;
	HeapTuple	tup;
	Oid			relid;

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);

	tup = get_catalog_object_by_oid(catrel, Anum_pg_datagrant_oid, grantoid);
	if (!HeapTupleIsValid(tup))
		elog(ERROR, "could not find tuple for data grant %u", grantoid);

	relid = ((Form_pg_datagrant) GETSTRUCT(tup))->dgrelid;
	CatalogTupleDelete(catrel, &tup->t_self);

	/* Invalidate plans and rewritten queries that depend on the table */
	CacheInvalidateRelcacheByRelid(relid);

	table_close(catrel, RowExclusiveLock);
}

/* Does the row's predicate mention this column? */
typedef struct
{
	AttrNumber	attnum;
	bool		found;
} predcolumn_context;

static bool
predcolumn_walker(Node *node, predcolumn_context *ctx)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varno == 1 && var->varattno == ctx->attnum)
		{
			ctx->found = true;
			return true;
		}
		return false;
	}
	return expression_tree_walker(node, predcolumn_walker, ctx);
}

bool
DataGrantPredicateUsesColumn(Oid grantoid, AttrNumber attnum)
{
	Relation	catrel;
	HeapTuple	tup;
	Datum		datum;
	bool		isnull;
	bool		result = false;

	catrel = table_open(DataGrantRelationId, AccessShareLock);
	tup = get_catalog_object_by_oid(catrel, Anum_pg_datagrant_oid, grantoid);
	if (HeapTupleIsValid(tup))
	{
		datum = heap_getattr(tup, Anum_pg_datagrant_dgqual,
							 RelationGetDescr(catrel), &isnull);
		if (!isnull)
		{
			predcolumn_context ctx;

			ctx.attnum = attnum;
			ctx.found = false;
			result = predcolumn_walker(
				(Node *) stringToNode(TextDatumGetCString(datum)), &ctx);
			result = ctx.found;
		}
	}
	table_close(catrel, AccessShareLock);

	return result;
}

/* database-wide switch: every business table is judged by data grants */
bool		data_grants_mandatory = false;

/*
 * is_system_namespace -- is this a namespace whose objects stay on the
 * ordinary permission path?
 */
static bool
is_system_namespace(Oid nspid)
{
	char	   *nspname;

	if (nspid == PG_CATALOG_NAMESPACE || nspid == PG_TOAST_NAMESPACE)
		return true;

	nspname = get_namespace_name(nspid);
	return nspname != NULL && strcmp(nspname, "information_schema") == 0;
}

/*
 * DataGrantsGoverned
 *		Is "rel" governed by data grants at all?
 *
 * A table is governed when the database-wide switch is on, or when it
 * carries data_grants_only.  System namespaces never are (E18).  Whether a
 * given session is exempt is decided by DataGrantsEnforced.
 */
bool
DataGrantsGoverned(Relation rel)
{
	if (!data_grants_mandatory && !RelationHasDataGrantsOnly(rel))
		return false;
	if (is_system_namespace(rel->rd_rel->relnamespace))
		return false;
	return true;
}

/*
 * DataGrantsEnforced
 *		Are "rel"'s data grants enforced, for a user identified by "user_id"?
 *
 * With a context nobody is exempt: the context cannot belong to a superuser,
 * and switching to an owner (SECURITY DEFINER, views, ...) must not escape
 * it (E14).  Without a context, superusers and the table owner are exempt;
 * the owner exemption is provisional.
 */
bool
DataGrantsEnforced(Relation rel, Oid user_id)
{
	if (!DataGrantsGoverned(rel))
		return false;
	if (identity_context_active())
		return true;
	if (superuser_arg(user_id))
		return false;
	if (object_ownercheck(RelationRelationId, RelationGetRelid(rel), user_id))
		return false;
	return true;
}

/*
 * DataGrantsEnforcedOid -- DataGrantsEnforced for a relation identified by OID
 */
bool
DataGrantsEnforcedOid(Oid relid)
{
	Relation	rel;
	bool		result;

	rel = RelationIdGetRelation(relid);
	if (rel == NULL)
		return false;
	result = DataGrantsEnforced(rel, GetUserId());
	RelationClose(rel);
	return result;
}

/*
 * GetDataGrantsForRoles
 *		Return the data grants and filters of "rel" whose grantee is one of
 *		"roles", as a list of DataGrantEntry (one per operation of a grant).
 *
 * "roles" is the set of data roles enabled by the current context; it is
 * empty when the transaction has no context, in which case no grant applies.
 * Column sets are resolved against the current table definition (dropped
 * columns excluded); predicates have their Vars numbered 1 (the caller
 * renumbers them).
 */
List *
GetDataGrantsForRoles(Relation rel, List *roles)
{
	List	   *result = NIL;
	TupleDesc	tupdesc = RelationGetDescr(rel);
	Bitmapset  *allcols = NULL;
	Relation	catrel;
	ScanKeyData skey;
	SysScanDesc scan;
	HeapTuple	tup;

	for (int i = 0; i < tupdesc->natts; i++)
	{
		if (!TupleDescAttr(tupdesc, i)->attisdropped)
			allcols = bms_add_member(allcols, i + 1);
	}

	catrel = table_open(DataGrantRelationId, AccessShareLock);
	ScanKeyInit(&skey, Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(RelationGetRelid(rel)));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 1, &skey);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_datagrant form = (Form_pg_datagrant) GETSTRUCT(tup);
		DataGrantEntry *entry;
		Datum		datum;
		bool		isnull;

		if (!list_member_oid(roles, form->dgrole))
			continue;

		entry = palloc0(sizeof(DataGrantEntry));
		entry->name = pstrdup(NameStr(form->dgname));
		entry->kind = form->dgkind;
		entry->cmd = form->dgcmd;

		datum = heap_getattr(tup, Anum_pg_datagrant_dgcols,
							 RelationGetDescr(catrel), &isnull);
		if (isnull)
			entry->cols = bms_copy(allcols);
		else
		{
			ArrayType  *arr = DatumGetArrayTypeP(datum);
			int16	   *attnums = (int16 *) ARR_DATA_PTR(arr);
			int			n = (ARR_NDIM(arr) == 0) ? 0 : ARR_DIMS(arr)[0];
			Bitmapset  *listed = NULL;

			for (int i = 0; i < n; i++)
				listed = bms_add_member(listed, attnums[i]);
			if (form->dgexcept)
				entry->cols = bms_difference(allcols, listed);
			else
				entry->cols = bms_intersect(allcols, listed);
		}

		datum = heap_getattr(tup, Anum_pg_datagrant_dgqual,
							 RelationGetDescr(catrel), &isnull);
		if (!isnull)
		{
			entry->qual = (Expr *) stringToNode(TextDatumGetCString(datum));
			if (validate_qual_vars_walker((Node *) entry->qual, rel))
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
						 errmsg("data grant \"%s\" on table \"%s\" references a column that was dropped or changed type",
								entry->name, RelationGetRelationName(rel))));
		}

		result = lappend(result, entry);
	}
	systable_endscan(scan);
	table_close(catrel, AccessShareLock);

	return result;
}

/*
 * Returns true if the predicate references a column that no longer matches
 * the table definition.  (Data grants are not tracked in pg_depend.)
 */
static bool
validate_qual_vars_walker(Node *node, Relation rel)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;
		TupleDesc	tupdesc = RelationGetDescr(rel);
		Form_pg_attribute att;

		if (var->varattno <= 0)
			return false;
		if (var->varattno > tupdesc->natts)
			return true;
		att = TupleDescAttr(tupdesc, var->varattno - 1);
		return att->attisdropped || att->atttypid != var->vartype ||
			att->atttypmod != var->vartypmod;
	}
	return expression_tree_walker(node, validate_qual_vars_walker, rel);
}

/*
 * Data roles
 *
 * A data role is an authorization principal for data grants.  It is
 * deliberately not a database role: it cannot log in, cannot own objects,
 * and is never granted to or from a database role.  The two naming spaces
 * are independent, so a data role and a database role may share a name.
 */

/*
 * CreateDataRole -- CREATE DATA ROLE
 */
void
CreateDataRole(CreateDataRoleStmt *stmt)
{
	Relation	rel;
	Oid			roleid;
	Datum		values[Natts_pg_datarole];
	bool		nulls[Natts_pg_datarole];
	NameData	rolename;
	HeapTuple	tup;

	if (stmt->replace)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("CREATE DATA ROLE does not support OR REPLACE")));

	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to create data role \"%s\"",
						stmt->datarolename)));

	if (OidIsValid(GetSysCacheOid1(DATAROLENAME, Anum_pg_datarole_oid,
								   CStringGetDatum(stmt->datarolename))))
		ereport(ERROR,
				(errcode(ERRCODE_DUPLICATE_OBJECT),
				 errmsg("data role \"%s\" already exists",
						stmt->datarolename)));

	rel = table_open(DataRoleRelationId, RowExclusiveLock);
	roleid = GetNewOidWithIndex(rel, DataRoleOidIndexId,
								Anum_pg_datarole_oid);

	MemSet(nulls, false, sizeof(nulls));
	namestrcpy(&rolename, stmt->datarolename);
	values[Anum_pg_datarole_oid - 1] = ObjectIdGetDatum(roleid);
	values[Anum_pg_datarole_drname - 1] = NameGetDatum(&rolename);

	tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
	CatalogTupleInsert(rel, tup);
	heap_freetuple(tup);

	table_close(rel, RowExclusiveLock);
}

/*
 * data_role_has_grants -- is the data role a grantee of any grant?
 */
static bool
data_role_has_grants(Oid roleid)
{
	Relation	rel = table_open(DataGrantRelationId, AccessShareLock);
	SysScanDesc scan;
	HeapTuple	tup;
	bool		found = false;

	scan = systable_beginscan(rel, InvalidOid, false, NULL, 0, NULL);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		Form_pg_datagrant form = (Form_pg_datagrant) GETSTRUCT(tup);

		if (form->dgrole == roleid)
		{
			found = true;
			break;
		}
	}
	systable_endscan(scan);
	table_close(rel, AccessShareLock);

	return found;
}

/*
 * DropDataRole -- DROP DATA ROLE [IF EXISTS]
 */
void
DropDataRole(DropDataRoleStmt *stmt)
{
	Relation	rel;
	ListCell   *cell;

	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to drop data roles")));

	rel = table_open(DataRoleRelationId, RowExclusiveLock);

	foreach(cell, stmt->roles)
	{
		char	   *rolename = strVal(lfirst(cell));
		HeapTuple	tup;

		tup = SearchSysCache1(DATAROLENAME, CStringGetDatum(rolename));
		if (!HeapTupleIsValid(tup))
		{
			if (!stmt->missing_ok)
				ereport(ERROR,
						(errcode(ERRCODE_UNDEFINED_OBJECT),
						 errmsg("data role \"%s\" does not exist",
								rolename)));
			ereport(NOTICE,
					(errmsg("data role \"%s\" does not exist, skipping",
							rolename)));
			continue;
		}

		if (data_role_has_grants(((Form_pg_datarole) GETSTRUCT(tup))->oid))
			ereport(ERROR,
					(errcode(ERRCODE_DEPENDENT_OBJECTS_STILL_EXIST),
					 errmsg("cannot drop data role \"%s\" because data grants depend on it",
							rolename)));

		CatalogTupleDelete(rel, &tup->t_self);
		ReleaseSysCache(tup);

		/* make the deletion visible to the next iteration */
		CommandCounterIncrement();
	}

	table_close(rel, RowExclusiveLock);
}
