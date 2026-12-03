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
#include "catalog/catalog.h"
#include "catalog/dependency.h"
#include "catalog/indexing.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_datagrant.h"
#include "commands/datagrant.h"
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


/* One operation of a privilege list, e.g. "UPDATE (phone, owner)" */
typedef struct DataGrantPriv
{
	char		cmd;			/* ACL_xxx_CHR, or DATAGRANT_CMD_ALL */
	bool		allcols;		/* no column list: all columns */
	List	   *cols;			/* column names, if !allcols */
	bool		except;			/* cols lists excluded columns */
} DataGrantPriv;

static void insert_data_grant_rows(Oid relid, const char *name, char kind,
								   const char *grantee, List *privs,
								   text *qualtext);
static List *parse_privilege_list(const char *str);
static Node *parse_data_grant_qual(Relation rel, const char *qualstr);
static Datum build_column_array(Relation rel, List *colnames);
static bool data_grant_exists(Relation catrel, Oid relid, const char *name);
static void check_data_grant_owner(Relation rel);
static bool validate_qual_vars_walker(Node *node, Relation rel);


/*
 * pg_create_data_grant(grant_name, rel, grantee, privs, qual)
 *
 * privs is a privilege list in the style of Oracle's CREATE DATA GRANT,
 * e.g. 'SELECT, UPDATE (phone, owner)' or 'SELECT (ALL COLUMNS EXCEPT ssn)'.
 * An operation without a column list covers all columns, including columns
 * added later.  qual NULL means true.
 */
Datum
pg_create_data_grant(PG_FUNCTION_ARGS)
{
	List	   *privs;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2) ||
		PG_ARGISNULL(3))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("name, relation, grantee and privileges must not be null")));

	privs = parse_privilege_list(text_to_cstring(PG_GETARG_TEXT_PP(3)));

	insert_data_grant_rows(PG_GETARG_OID(1), NameStr(*PG_GETARG_NAME(0)),
						   DATAGRANT_KIND_GRANT,
						   text_to_cstring(PG_GETARG_TEXT_PP(2)), privs,
						   PG_ARGISNULL(4) ? NULL : PG_GETARG_TEXT_PP(4));
	PG_RETURN_VOID();
}

/*
 * pg_create_data_filter(filter_name, rel, grantee, keep_cols, qual)
 *
 * keep_cols lists the columns that stay readable through the filter
 * (NULL = all columns); qual restricts the readable rows (NULL = true).
 * A filter only applies to SELECT.
 */
Datum
pg_create_data_filter(PG_FUNCTION_ARGS)
{
	DataGrantPriv *priv;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || PG_ARGISNULL(2))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("name, relation and grantee must not be null")));

	priv = palloc0(sizeof(DataGrantPriv));
	priv->cmd = DATAGRANT_CMD_ALL;
	priv->allcols = PG_ARGISNULL(3);
	if (!priv->allcols)
	{
		Datum	   *elems;
		bool	   *elemnulls;
		int			nelems;

		deconstruct_array_builtin(PG_GETARG_ARRAYTYPE_P(3), TEXTOID,
								  &elems, &elemnulls, &nelems);
		for (int i = 0; i < nelems; i++)
		{
			if (elemnulls[i])
				ereport(ERROR,
						(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
						 errmsg("column name must not be null")));
			priv->cols = lappend(priv->cols, TextDatumGetCString(elems[i]));
		}
	}

	insert_data_grant_rows(PG_GETARG_OID(1), NameStr(*PG_GETARG_NAME(0)),
						   DATAGRANT_KIND_FILTER,
						   text_to_cstring(PG_GETARG_TEXT_PP(2)),
						   list_make1(priv),
						   PG_ARGISNULL(4) ? NULL : PG_GETARG_TEXT_PP(4));
	PG_RETURN_VOID();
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
	ScanKeyData skey[2];
	SysScanDesc scan;
	HeapTuple	tup;
	ObjectAddresses *objects = new_object_addresses();
	bool		found = false;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("grant name and relation must not be null")));
	name = PG_GETARG_NAME(0);
	relid = PG_GETARG_OID(1);

	rel = table_open(relid, AccessExclusiveLock);
	check_data_grant_owner(rel);

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);
	ScanKeyInit(&skey[0], Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&skey[1], Anum_pg_datagrant_dgname, BTEqualStrategyNumber,
				F_NAMEEQ, NameGetDatum(name));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 2, skey);
	while (HeapTupleIsValid(tup = systable_getnext(scan)))
	{
		ObjectAddress object;

		ObjectAddressSet(object, DataGrantRelationId,
						 ((Form_pg_datagrant) GETSTRUCT(tup))->oid);
		add_exact_object_address(&object, objects);
		found = true;
	}
	systable_endscan(scan);
	table_close(catrel, RowExclusiveLock);

	if (!found)
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_OBJECT),
				 errmsg("data grant \"%s\" for table \"%s\" does not exist",
						NameStr(*name), RelationGetRelationName(rel))));

	/* Removes the rows together with their pg_depend and pg_shdepend rows */
	performMultipleDeletions(objects, DROP_RESTRICT, 0);
	free_object_addresses(objects);

	CacheInvalidateRelcache(rel);

	table_close(rel, NoLock);

	PG_RETURN_VOID();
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
 * Store a grant (one row per operation) or a filter.
 */
static void
insert_data_grant_rows(Oid relid, const char *name, char kind,
					   const char *grantee, List *privs, text *qualtext)
{
	Oid			roleid;
	Relation	rel;
	Relation	catrel;
	Node	   *qual = NULL;
	NameData	namedata;
	Bitmapset  *listcols = NULL;
	Oid			anchoroid = InvalidOid;
	bool		anchor = false;
	int			x;
	ListCell   *lc;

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

	if (qualtext != NULL)
		qual = parse_data_grant_qual(rel, text_to_cstring(qualtext));

	catrel = table_open(DataGrantRelationId, RowExclusiveLock);

	if (data_grant_exists(catrel, relid, name))
		ereport(ERROR,
				(errcode(ERRCODE_DUPLICATE_OBJECT),
				 errmsg("data grant \"%s\" for table \"%s\" already exists",
						name, RelationGetRelationName(rel))));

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

			/*
			 * The first row stands for the whole grant: it carries all the
			 * dependencies, and the other rows depend on it internally.
			 */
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

			/* the grantee */
			if (OidIsValid(roleid))
			{
				ObjectAddressSet(target, AuthIdRelationId, roleid);
				recordSharedDependencyOn(&myself, &target,
										 SHARED_DEPENDENCY_POLICY);
			}
		}
		else
		{
			ObjectAddress front;

			ObjectAddressSet(front, DataGrantRelationId, anchoroid);
			recordDependencyOn(&myself, &front, DEPENDENCY_INTERNAL);
		}
	}

	/* Invalidate plans and rewritten queries that depend on the table */
	CacheInvalidateRelcache(rel);

	table_close(catrel, RowExclusiveLock);
	table_close(rel, NoLock);
}

/*
 * Tokenizer for privilege lists: identifiers (double quotes allowed),
 * '(', ')' and ','.  Returns NULL at end of string.
 */
static char *
next_priv_token(const char **pp, bool *quoted)
{
	const char *p = *pp;
	const char *start;

	while (scanner_isspace(*p))
		p++;
	*quoted = false;
	if (*p == '\0')
	{
		*pp = p;
		return NULL;
	}
	if (*p == '(' || *p == ')' || *p == ',')
	{
		*pp = p + 1;
		return pnstrdup(p, 1);
	}

	if (*p == '"')
	{
		StringInfoData buf;

		initStringInfo(&buf);
		*quoted = true;
		p++;
		for (;;)
		{
			if (*p == '\0')
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("unterminated quoted identifier in privilege list")));
			if (*p == '"')
			{
				if (p[1] != '"')
					break;
				p++;
			}
			appendStringInfoChar(&buf, *p++);
		}
		*pp = p + 1;
		return buf.data;
	}

	start = p;
	while (*p && !scanner_isspace(*p) && *p != '(' && *p != ')' &&
		   *p != ',' && *p != '"')
		p++;
	*pp = p;
	return downcase_identifier(start, p - start, false, false);
}

static bool
is_keyword(const char *tok, bool quoted, const char *kw)
{
	return tok != NULL && !quoted && strcmp(tok, kw) == 0;
}

/*
 * Parse a privilege list:
 *
 *	 privs	 := priv [ ',' priv ... ]
 *	 priv	 := { SELECT | INSERT | UPDATE | DELETE } [ '(' collist ')' ]
 *	 collist := [ ALL COLUMNS EXCEPT ] column [ ',' column ... ]
 */
static List *
parse_privilege_list(const char *str)
{
	List	   *result = NIL;
	const char *p = str;
	char	   *tok;
	bool		quoted;
	bool		seen[256] = {false};

	for (;;)
	{
		DataGrantPriv *priv = palloc0(sizeof(DataGrantPriv));

		tok = next_priv_token(&p, &quoted);
		if (is_keyword(tok, quoted, "select"))
			priv->cmd = ACL_SELECT_CHR;
		else if (is_keyword(tok, quoted, "insert"))
			priv->cmd = ACL_INSERT_CHR;
		else if (is_keyword(tok, quoted, "update"))
			priv->cmd = ACL_UPDATE_CHR;
		else if (is_keyword(tok, quoted, "delete"))
			priv->cmd = ACL_DELETE_CHR;
		else
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("invalid privilege list \"%s\"", str),
					 errdetail("Expected SELECT, INSERT, UPDATE or DELETE.")));

		if (seen[(unsigned char) priv->cmd])
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("privilege \"%s\" listed more than once", tok)));
		seen[(unsigned char) priv->cmd] = true;
		priv->allcols = true;

		tok = next_priv_token(&p, &quoted);
		if (tok != NULL && !quoted && strcmp(tok, "(") == 0)
		{
			if (priv->cmd == ACL_DELETE_CHR)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						 errmsg("DELETE cannot have a column list"),
						 errdetail("Deleting is a row-level operation.")));
			priv->allcols = false;

			tok = next_priv_token(&p, &quoted);
			if (is_keyword(tok, quoted, "all"))
			{
				tok = next_priv_token(&p, &quoted);
				if (!is_keyword(tok, quoted, "columns"))
					ereport(ERROR,
							(errcode(ERRCODE_SYNTAX_ERROR),
							 errmsg("invalid privilege list \"%s\"", str),
							 errdetail("Expected ALL COLUMNS EXCEPT.")));
				tok = next_priv_token(&p, &quoted);
				if (!is_keyword(tok, quoted, "except"))
					ereport(ERROR,
							(errcode(ERRCODE_SYNTAX_ERROR),
							 errmsg("invalid privilege list \"%s\"", str),
							 errdetail("Expected ALL COLUMNS EXCEPT.")));
				priv->except = true;
				tok = next_priv_token(&p, &quoted);
			}

			for (;;)
			{
				if (tok == NULL ||
					(!quoted && (strcmp(tok, "(") == 0 ||
								 strcmp(tok, ")") == 0 ||
								 strcmp(tok, ",") == 0)))
					ereport(ERROR,
							(errcode(ERRCODE_SYNTAX_ERROR),
							 errmsg("invalid privilege list \"%s\"", str),
							 errdetail("Expected a column name.")));
				priv->cols = lappend(priv->cols, tok);

				tok = next_priv_token(&p, &quoted);
				if (tok != NULL && !quoted && strcmp(tok, ",") == 0)
				{
					tok = next_priv_token(&p, &quoted);
					continue;
				}
				if (tok != NULL && !quoted && strcmp(tok, ")") == 0)
					break;
				ereport(ERROR,
						(errcode(ERRCODE_SYNTAX_ERROR),
						 errmsg("invalid privilege list \"%s\"", str),
						 errdetail("Expected \",\" or \")\".")));
			}
			tok = next_priv_token(&p, &quoted);
		}

		result = lappend(result, priv);

		if (tok == NULL)
			break;
		if (quoted || strcmp(tok, ",") != 0)
			ereport(ERROR,
					(errcode(ERRCODE_SYNTAX_ERROR),
					 errmsg("invalid privilege list \"%s\"", str),
					 errdetail("Expected \",\" between privileges.")));
	}

	return result;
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

static bool
data_grant_exists(Relation catrel, Oid relid, const char *name)
{
	ScanKeyData skey[2];
	SysScanDesc scan;
	bool		result;

	ScanKeyInit(&skey[0], Anum_pg_datagrant_dgrelid, BTEqualStrategyNumber,
				F_OIDEQ, ObjectIdGetDatum(relid));
	ScanKeyInit(&skey[1], Anum_pg_datagrant_dgname, BTEqualStrategyNumber,
				F_NAMEEQ, CStringGetDatum(name));
	scan = systable_beginscan(catrel, DataGrantRelidNameIndexId, true,
							  NULL, 2, skey);
	result = HeapTupleIsValid(systable_getnext(scan));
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

/*
 * DataGrantsEnforced
 *		Do data grants restrict what "user_id" can do with "rel"?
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
 *		as a list of DataGrantEntry (one per operation of a grant).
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
