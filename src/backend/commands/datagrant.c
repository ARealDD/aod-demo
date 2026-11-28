/*-------------------------------------------------------------------------
 *
 * datagrant.c
 *	  Management of data grants and data filters (cell-level access control).
 *
 * A data grant authorizes SELECT on (column set) x (rows satisfying a
 * predicate) of a table, for a role.  A data filter narrows the rows and
 * the columns that data grants make visible.  Enforcement is switched on
 * per table with the "data_grants_only" reloption, and is done by the
 * rewriter (see rewrite/rewriteDataGrant.c).
 *
 * This is a demo: grants are registered through SQL functions instead of
 * dedicated DDL, and they are not tracked in pg_depend (they are removed
 * together with their table; a predicate whose columns were dropped or
 * retyped raises an error when used).
 *
 * src/backend/commands/datagrant.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "catalog/catalog.h"
#include "catalog/indexing.h"
#include "catalog/pg_datagrant.h"
#include "commands/datagrant.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_clause.h"
#include "parser/parse_collate.h"
#include "parser/parse_node.h"
#include "parser/parse_relation.h"
#include "parser/parser.h"
#include "rewrite/rewriteManip.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"


static Oid	create_data_grant_common(FunctionCallInfo fcinfo, char kind,
									 ArrayType *colsarr, text *qualtext,
									 bool except_cols);
static Node *parse_data_grant_qual(Relation rel, const char *qualstr);
static Datum build_column_array(Relation rel, ArrayType *colsarr);
static Oid	find_data_grant(Relation catrel, Oid relid, const char *name);
static void check_data_grant_owner(Relation rel);
static bool validate_qual_vars_walker(Node *node, Relation rel);


/*
 * pg_create_data_grant(grant_name, rel, grantee, cols, qual, except_cols)
 *
 * cols NULL means all columns (including columns added later); with
 * except_cols, cols lists the columns NOT covered.  qual NULL means true.
 */
Datum
pg_create_data_grant(PG_FUNCTION_ARGS)
{
	ArrayType  *cols = PG_ARGISNULL(3) ? NULL : PG_GETARG_ARRAYTYPE_P(3);
	text	   *qual = PG_ARGISNULL(4) ? NULL : PG_GETARG_TEXT_PP(4);
	bool		except_cols = PG_ARGISNULL(5) ? false : PG_GETARG_BOOL(5);

	if (except_cols && cols == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("except_cols requires a column list")));

	PG_RETURN_OID(create_data_grant_common(fcinfo, DATAGRANT_KIND_GRANT,
										   cols, qual, except_cols));
}

/*
 * pg_create_data_filter(filter_name, rel, grantee, keep_cols, qual)
 *
 * keep_cols lists the columns that stay visible through the filter
 * (NULL = all columns); qual restricts the visible rows (NULL = true).
 */
Datum
pg_create_data_filter(PG_FUNCTION_ARGS)
{
	ArrayType  *cols = PG_ARGISNULL(3) ? NULL : PG_GETARG_ARRAYTYPE_P(3);
	text	   *qual = PG_ARGISNULL(4) ? NULL : PG_GETARG_TEXT_PP(4);

	PG_RETURN_OID(create_data_grant_common(fcinfo, DATAGRANT_KIND_FILTER,
										   cols, qual, false));
}

/*
 * pg_drop_data_grant(grant_name, rel) -- drops a grant or a filter
 */
Datum
pg_drop_data_grant(PG_FUNCTION_ARGS)
{
	Name		name;
	Oid			relid;
	Relation	rel;
	Relation	catrel;
	Oid			dgoid;
	ScanKeyData skey;
	SysScanDesc scan;
	HeapTuple	tup;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("grant name and relation must not be null")));
	name = PG_GETARG_NAME(0);
	relid = PG_GETARG_OID(1);

	rel = table_open(relid, AccessExclusiveLock);
	check_data_grant_owner(rel);

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);
	dgoid = find_data_grant(catrel, relid, NameStr(*name));
	if (!OidIsValid(dgoid))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_OBJECT),
				 errmsg("data grant \"%s\" for table \"%s\" does not exist",
						NameStr(*name), RelationGetRelationName(rel))));

	ScanKeyInit(&skey, Anum_pg_datagrant_oid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(dgoid));
	scan = systable_beginscan(catrel, DataGrantOidIndexId, true,
							  NULL, 1, &skey);
	tup = systable_getnext(scan);
	if (HeapTupleIsValid(tup))
		CatalogTupleDelete(catrel, &tup->t_self);
	systable_endscan(scan);

	CacheInvalidateRelcache(rel);

	table_close(catrel, RowExclusiveLock);
	table_close(rel, NoLock);

	PG_RETURN_VOID();
}

/*
 * is_column_authorized(col)
 *
 * The rewriter replaces every call whose argument is a column of a table
 * in the query by the column's visibility condition.  Reaching here means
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


static Oid
create_data_grant_common(FunctionCallInfo fcinfo, char kind,
						 ArrayType *colsarr, text *qualtext, bool except_cols)
{
	Name		name;
	Oid			relid;
	char	   *grantee;
	Oid			roleid;
	Relation	rel;
	Relation	catrel;
	Oid			dgoid;
	Datum		values[Natts_pg_datagrant];
	bool		nulls[Natts_pg_datagrant];
	HeapTuple	tup;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("name, relation and grantee must not be null")));
	name = PG_GETARG_NAME(0);
	relid = PG_GETARG_OID(1);
	grantee = text_to_cstring(PG_GETARG_TEXT_PP(2));

	rel = table_open(relid, AccessExclusiveLock);

	if (rel->rd_rel->relkind != RELKIND_RELATION)
		ereport(ERROR,
				(errcode(ERRCODE_WRONG_OBJECT_TYPE),
				 errmsg("data grants are only supported on plain tables"),
				 errdetail("\"%s\" is not a plain table.",
						   RelationGetRelationName(rel))));
	check_data_grant_owner(rel);

	if (pg_strcasecmp(grantee, "public") == 0)
		roleid = InvalidOid;
	else
		roleid = get_role_oid(grantee, false);

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);

	if (OidIsValid(find_data_grant(catrel, relid, NameStr(*name))))
		ereport(ERROR,
				(errcode(ERRCODE_DUPLICATE_OBJECT),
				 errmsg("data grant \"%s\" for table \"%s\" already exists",
						NameStr(*name), RelationGetRelationName(rel))));

	memset(nulls, false, sizeof(nulls));

	dgoid = GetNewOidWithIndex(catrel, DataGrantOidIndexId,
							   Anum_pg_datagrant_oid);
	values[Anum_pg_datagrant_oid - 1] = ObjectIdGetDatum(dgoid);
	values[Anum_pg_datagrant_dgname - 1] = NameGetDatum(name);
	values[Anum_pg_datagrant_dgrelid - 1] = ObjectIdGetDatum(relid);
	values[Anum_pg_datagrant_dgkind - 1] = CharGetDatum(kind);
	values[Anum_pg_datagrant_dgrole - 1] = ObjectIdGetDatum(roleid);
	values[Anum_pg_datagrant_dgexcept - 1] = BoolGetDatum(except_cols);

	if (colsarr != NULL)
		values[Anum_pg_datagrant_dgcols - 1] = build_column_array(rel, colsarr);
	else
		nulls[Anum_pg_datagrant_dgcols - 1] = true;

	if (qualtext != NULL)
	{
		Node	   *qual = parse_data_grant_qual(rel,
												 text_to_cstring(qualtext));

		values[Anum_pg_datagrant_dgqual - 1] =
			CStringGetTextDatum(nodeToString(qual));
	}
	else
		nulls[Anum_pg_datagrant_dgqual - 1] = true;

	tup = heap_form_tuple(RelationGetDescr(catrel), values, nulls);
	CatalogTupleInsert(catrel, tup);
	heap_freetuple(tup);

	/* Invalidate plans and rewritten queries that depend on the table */
	CacheInvalidateRelcache(rel);

	table_close(catrel, RowExclusiveLock);
	table_close(rel, NoLock);

	return dgoid;
}

/*
 * Parse and analyze a predicate given as text, in the scope of "rel".
 *
 * The predicate is a policy: it is evaluated on the raw (unmasked) values.
 * Sub-queries are rejected to avoid recursion between policies (cross-table
 * grants are a separate feature); volatile functions are rejected because
 * the row condition and the per-column conditions are evaluated separately
 * and must agree on every row.
 */
static Node *
parse_data_grant_qual(Relation rel, const char *qualstr)
{
	List	   *raw;
	RawStmt    *rawstmt;
	SelectStmt *stmt;
	ResTarget  *target;
	ParseState *pstate;
	ParseNamespaceItem *nsitem;
	Node	   *qual;

	/*
	 * Parse as a bare expression: the PL/pgSQL expression mode parses a
	 * SELECT without the SELECT keyword.  Insist on a single unnamed target
	 * and no other clause, so the text cannot smuggle in anything else.
	 */
	raw = raw_parser(qualstr, RAW_PARSE_PLPGSQL_EXPR);
	rawstmt = linitial_node(RawStmt, raw);
	stmt = (SelectStmt *) rawstmt->stmt;
	if (list_length(raw) != 1 || !IsA(stmt, SelectStmt) ||
		list_length(stmt->targetList) != 1 ||
		stmt->distinctClause != NIL || stmt->fromClause != NIL ||
		stmt->whereClause != NULL || stmt->groupClause != NIL ||
		stmt->havingClause != NULL || stmt->windowClause != NIL ||
		stmt->sortClause != NIL || stmt->limitOffset != NULL ||
		stmt->limitCount != NULL || stmt->lockingClause != NIL ||
		stmt->op != SETOP_NONE)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("data grant predicate must be a single boolean expression")));
	target = linitial_node(ResTarget, stmt->targetList);
	if (target->name != NULL)
		ereport(ERROR,
				(errcode(ERRCODE_SYNTAX_ERROR),
				 errmsg("data grant predicate must be a single boolean expression")));

	pstate = make_parsestate(NULL);
	pstate->p_sourcetext = qualstr;
	nsitem = addRangeTableEntryForRelation(pstate, rel, AccessShareLock,
										   NULL, false, false);
	addNSItemToQuery(pstate, nsitem, false, true, true);

	qual = transformWhereClause(pstate, target->val, EXPR_KIND_POLICY,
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
 * Convert a text[] of column names into a sorted int2[] of attnums.
 */
static Datum
build_column_array(Relation rel, ArrayType *colsarr)
{
	Datum	   *elems;
	bool	   *elemnulls;
	int			nelems;
	Bitmapset  *cols = NULL;
	Datum	   *attnums;
	int			n = 0;
	int			x;

	deconstruct_array_builtin(colsarr, TEXTOID, &elems, &elemnulls, &nelems);
	for (int i = 0; i < nelems; i++)
	{
		char	   *colname;
		AttrNumber	attnum;

		if (elemnulls[i])
			ereport(ERROR,
					(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
					 errmsg("column name must not be null")));
		colname = TextDatumGetCString(elems[i]);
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

static Oid
find_data_grant(Relation catrel, Oid relid, const char *name)
{
	ScanKeyData skey[2];
	SysScanDesc scan;
	HeapTuple	tup;
	Oid			result = InvalidOid;

	ScanKeyInit(&skey[0], Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&skey[1], Anum_pg_datagrant_dgname, BTEqualStrategyNumber,
				F_NAMEEQ, CStringGetDatum(name));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 2, skey);
	tup = systable_getnext(scan);
	if (HeapTupleIsValid(tup))
		result = ((Form_pg_datagrant) GETSTRUCT(tup))->oid;
	systable_endscan(scan);

	return result;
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
 * RemoveDataGrantsForRelation -- called when a table is dropped
 */
void
RemoveDataGrantsForRelation(Oid relid)
{
	Relation	catrel;
	ScanKeyData skey;
	SysScanDesc scan;
	HeapTuple	tup;

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);
	ScanKeyInit(&skey, Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 1, &skey);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
		CatalogTupleDelete(catrel, &tup->t_self);
	systable_endscan(scan);
	table_close(catrel, RowExclusiveLock);
}

/*
 * DataGrantsEnforced
 *		Do data grants restrict what "user_id" sees in "rel"?
 *
 * True when the table has data_grants_only set and the user is neither a
 * superuser nor the table owner (the same exemptions as row-level security
 * without FORCE).
 */
bool
DataGrantsEnforced(Relation rel, Oid user_id)
{
	if (!RelationHasDataGrantsOnly(rel))
		return false;
	if (superuser_arg(user_id))
		return false;
	if (object_ownercheck(RelationRelationId, RelationGetRelid(rel), user_id))
		return false;
	return true;
}

/*
 * GetDataGrantsForUser
 *		Return the data grants and filters of "rel" that apply to "user_id",
 *		as a list of DataGrantEntry.
 *
 * Column sets are resolved against the current table definition (dropped
 * columns excluded); predicates have their Vars numbered 1 (the caller
 * renumbers them).
 */
List *
GetDataGrantsForUser(Relation rel, Oid user_id)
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

		if (OidIsValid(form->dgrole) &&
			!has_privs_of_role(user_id, form->dgrole))
			continue;

		entry = palloc0(sizeof(DataGrantEntry));
		entry->name = pstrdup(NameStr(form->dgname));
		entry->kind = form->dgkind;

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
