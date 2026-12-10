/*-------------------------------------------------------------------------
 *
 * rewriteDataGrant.c
 *	  Enforcement of data grants (cell-level access control) in the rewriter.
 *
 * For an operation op (SELECT, INSERT, UPDATE, DELETE) on a table T
 * protected by data grants:
 *
 *		R^op(r)   = (OR { P_i(r) : op in grant i }) [AND (AND_j Q_j(r))]
 *		V_c^op(r) = OR { P_i(r) : op in grant i, c in C_i^op }
 *
 * where grant i authorizes op on columns C_i^op for rows satisfying P_i,
 * and filter j keeps columns C'_j on rows satisfying Q_j.  As in Oracle,
 * filters only apply to SELECT (the filter part is absent from R^op for
 * other operations); they still narrow UPDATE and DELETE indirectly, since
 * only rows passing R^SELECT can be modified.
 *
 * Reading: the user sees a "table with holes": rows with R^SELECT, and each
 * column c replaced by NULL where V_c^SELECT is false.  R^SELECT is added to
 * the RTE's securityQuals (the same channel as row-level security, so the
 * planner evaluates it before any leaky user qual), and every reference to
 * a column of T in the query is replaced by "CASE WHEN V_c THEN c END".
 * Masking thus happens when the value is read, so WHERE, JOIN, ORDER BY,
 * GROUP BY etc. only ever see masked values.  Grant predicates themselves
 * are evaluated on the raw values.
 *
 * Writing (W = columns written by the statement):
 *		UPDATE	pre:  R^SELECT(old) AND R^UPDATE(old) AND V_c^UPDATE(old), c in W
 *				post: R^UPDATE(new) AND V_c^UPDATE(new), c in W
 *		DELETE	pre:  R^SELECT(old) AND R^DELETE(old)
 *		INSERT	post: R^INSERT(new) AND V_c^INSERT(new), c in W
 * Rows failing the pre-condition are skipped (securityQuals); a new row
 * failing the post-condition raises an error (WithCheckOption).  Reads in a
 * data modification statement follow the SELECT rules, except that:
 *	- a column the user cannot read at all must not be referenced in WHERE
 *	  or SET (error at rewrite time);
 *	- a SET expression reading a masked cell raises an error on the rows
 *	  actually updated, instead of writing a value computed from NULL.
 *
 * Columns are grouped by "signature" (the set of grants covering them):
 * a column covered by all grants of op needs no condition (R^op implies
 * V_c^op), a column covered by none is unauthorized, and a column whose
 * condition is implied by every other grant's predicate (predicate_implied_by)
 * needs no condition either.  Hence every V_c below is "relative to R^op".
 *
 * is_column_authorized(t.c [, op]) is replaced by V_c^op (or a constant).
 *
 * src/backend/rewrite/rewriteDataGrant.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_datagrant.h"
#include "catalog/pg_type.h"
#include "commands/datagrant.h"
#include "commands/identity.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_relation.h"
#include "parser/parsetree.h"
#include "rewrite/rewriteDataGrant.h"
#include "rewrite/rewriteManip.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"


/* GUC */

typedef enum DataGrantOp
{
	DGOP_SELECT,
	DGOP_INSERT,
	DGOP_UPDATE,
	DGOP_DELETE,
} DataGrantOp;

#define DGOP_COUNT 4

static const char dgop_cmd[DGOP_COUNT] = {
	ACL_SELECT_CHR, ACL_INSERT_CHR, ACL_UPDATE_CHR, ACL_DELETE_CHR
};
static const char *const dgop_name[DGOP_COUNT] = {
	"SELECT", "INSERT", "UPDATE", "DELETE"
};

/* Conditions for one operation on one RTE */
typedef struct DataGrantOpInfo
{
	bool		computed;
	bool		any_grant;		/* some grant of this operation applies */
	Expr	   *grantqual;		/* OR of the grants' predicates; NULL = true */
	Expr	   *rowqual;		/* R^op = grantqual AND filters; NULL = true */
	bool	   *colnull;		/* [1..natts]: cell never authorized */
	Expr	  **colcond;		/* [1..natts]: V_c^op given R^op; NULL = true */
	bool		has_masks;		/* some column has colnull or colcond */
} DataGrantOpInfo;

/* Per-RTE information */
typedef struct DataGrantRteInfo
{
	RangeTblEntry *rte;
	int			rt_index;
	Oid			relid;
	char	   *relname;
	bool		enforced;		/* data grants restrict this RTE */
	int			natts;
	TupleDesc	tupdesc;
	List	   *entries;		/* DataGrantEntry, Vars renumbered */
	List	   *filterquals;	/* filter predicates (SELECT only) */
	Bitmapset  *allcols;		/* non-dropped columns */
	Bitmapset  *kept;			/* columns kept by every filter (SELECT) */
	DataGrantOpInfo ops[DGOP_COUNT];
} DataGrantRteInfo;

/* How column references are treated, depending on the clause */
typedef enum DataGrantMode
{
	DGM_READ,					/* mask (SELECT rules) */
	DGM_WHERE_WRITE,			/* mask; unreadable column is an error */
	DGM_SET,					/* masked cell is a run-time error */
	DGM_RETURNING,				/* mask, also requiring R^SELECT of the row */
} DataGrantMode;

typedef struct
{
	DataGrantRteInfo **infos;	/* indexed by rtindex */
	int			nrtes;
	int			sublevels_up;
	int			result_relation;
	DataGrantMode mode;
} datagrant_mutator_context;

/* Column condition cache entry, keyed by signature */
typedef struct
{
	Bitmapset  *sig;
	Expr	   *cond;
} SigCondition;


static DataGrantOpInfo *get_op(DataGrantRteInfo *info, DataGrantOp op);
static Expr *column_condition(List *grants, List *filterquals,
							  Bitmapset *sig);
static Expr *make_and(List *quals);
static Expr *prepare_cond(Expr *cond, Var *var);
static Node *mask_column_var(datagrant_mutator_context *ctx,
							 DataGrantRteInfo *info, Var *var);
static Node *mask_wholerow_var(datagrant_mutator_context *ctx,
							   DataGrantRteInfo *info, Var *var);
static Node *column_authorized_expr(datagrant_mutator_context *ctx,
									DataGrantRteInfo *info, Var *var,
									DataGrantOp op);
static Node *datagrant_mutator(Node *node, datagrant_mutator_context *ctx);
static Node *mutate_qual(Node *node, datagrant_mutator_context *ctx);
static Node *mutate_clause(Node *node, datagrant_mutator_context *ctx,
						   DataGrantMode mode);
static bool contains_is_column_authorized(Node *node, void *context);
static void add_write_conditions(Query *parsetree, DataGrantRteInfo *info,
								 RTEPermissionInfo *perminfo);
static void no_privilege_error(DataGrantRteInfo *info, DataGrantOp op);


/*
 * The user whose data grants apply to a relation RTE: the RTE's checkAsUser
 * (e.g. the owner of a view that is not security_invoker), else the current
 * user.
 */
static Oid
rte_check_user(Query *parsetree, RangeTblEntry *rte)
{
	Oid			user_id = GetUserId();

	if (rte->perminfoindex != 0)
	{
		RTEPermissionInfo *perminfo =
			getRTEPermissionInfo(parsetree->rteperminfos, rte);

		if (OidIsValid(perminfo->checkAsUser))
			user_id = perminfo->checkAsUser;
	}
	return user_id;
}

/*
 * Fill in info for an RTE on which rel's data grants are enforced for
 * user_id.  Predicates are renumbered to info->rt_index.
 */
static void
init_enforced_info(DataGrantRteInfo *info, Relation rel, Oid user_id)
{
	TupleDesc	tupdesc = RelationGetDescr(rel);

	info->enforced = true;
	info->relid = RelationGetRelid(rel);
	info->relname = pstrdup(RelationGetRelationName(rel));
	info->natts = tupdesc->natts;
	info->tupdesc = CreateTupleDescCopy(tupdesc);
	for (int i = 0; i < tupdesc->natts; i++)
	{
		if (!TupleDescAttr(tupdesc, i)->attisdropped)
			info->allcols = bms_add_member(info->allcols, i + 1);
	}

	info->kept = bms_copy(info->allcols);
	info->entries = GetDataGrantsForRoles(rel, get_identity_role_oids());
	foreach_ptr(DataGrantEntry, e, info->entries)
	{
		if (e->qual)
			ChangeVarNodes((Node *) e->qual, 1, info->rt_index, 0);
		if (e->kind == DATAGRANT_KIND_FILTER)
		{
			info->kept = bms_intersect(info->kept, e->cols);
			if (e->qual)
				info->filterquals = lappend(info->filterquals, e->qual);
		}
	}
}

/*
 * ApplyDataGrants
 *		Apply data grants to the relation RTEs of one query level.
 *
 * Called by fireRIRrules after views have been expanded and sub-queries
 * processed, and before row-level security policies are added.  Column
 * references to this level's tables are replaced throughout the query,
 * including outer references from sub-queries and SubLinks.
 */
void
ApplyDataGrants(Query *parsetree)
{
	int			nrtes = list_length(parsetree->rtable);
	DataGrantRteInfo **infos;
	bool		any_rel = false;
	bool		any_masks = false;
	int			rt_index;
	ListCell   *lc;

	if (nrtes == 0)
		return;

	infos = palloc0(sizeof(DataGrantRteInfo *) * (nrtes + 1));

	rt_index = 0;
	foreach(lc, parsetree->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);
		DataGrantRteInfo *info;
		Relation	rel;
		Oid			user_id;

		++rt_index;
		if (rte->rtekind != RTE_RELATION)
			continue;

		info = palloc0(sizeof(DataGrantRteInfo));
		info->rte = rte;
		info->rt_index = rt_index;
		infos[rt_index] = info;
		any_rel = true;

		if (rte->relkind != RELKIND_RELATION)
			continue;

		rel = table_open(rte->relid, NoLock);
		user_id = rte_check_user(parsetree, rte);

		/*
		 * The result depends on the user (owner and superuser exemptions):
		 * force re-rewrite when it changes, even if exempt right now.  The
		 * identity context is tracked by the plan cache separately.
		 */
		if (DataGrantsGoverned(rel))
			parsetree->hasRowSecurity = true;

		if (DataGrantsEnforced(rel, user_id))
		{
			if (rt_index == parsetree->resultRelation &&
				(parsetree->commandType == CMD_MERGE ||
				 parsetree->onConflict != NULL))
				ereport(ERROR,
						(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						 errmsg("%s is not supported on table \"%s\" protected by data grants",
								parsetree->commandType == CMD_MERGE ?
								"MERGE" : "INSERT ... ON CONFLICT",
								RelationGetRelationName(rel))));

			init_enforced_info(info, rel, user_id);

			any_masks |= get_op(info, DGOP_SELECT)->has_masks;

			/*
			 * RETURNING must also hide rows that are no longer readable
			 * after the modification, even if no column is masked.
			 */
			if (rt_index == parsetree->resultRelation &&
				parsetree->returningList != NIL &&
				get_op(info, DGOP_SELECT)->rowqual != NULL)
				any_masks = true;
		}
		table_close(rel, NoLock);
	}

	if (!any_rel)
		return;

	if (any_masks ||
		query_tree_walker(parsetree, contains_is_column_authorized, NULL, 0))
	{
		datagrant_mutator_context ctx;
		List	  **saved_squals;
		List	   *saved_wcos;
		List	   *targetList;
		FromExpr   *jointree;
		List	   *returningList;
		bool		is_write;
		int			i;

		/*
		 * Security quals and check options already attached are policies
		 * and must see raw values: detach them while mutating.
		 */
		saved_squals = palloc(sizeof(List *) * nrtes);
		i = 0;
		foreach(lc, parsetree->rtable)
		{
			RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

			saved_squals[i++] = rte->securityQuals;
			rte->securityQuals = NIL;
		}
		saved_wcos = parsetree->withCheckOptions;
		parsetree->withCheckOptions = NIL;

		/* Clauses with special treatment are mutated separately */
		targetList = parsetree->targetList;
		jointree = parsetree->jointree;
		returningList = parsetree->returningList;
		parsetree->targetList = NIL;
		parsetree->jointree = NULL;
		parsetree->returningList = NIL;

		ctx.infos = infos;
		ctx.nrtes = nrtes;
		ctx.sublevels_up = 0;
		ctx.result_relation = parsetree->resultRelation;
		ctx.mode = DGM_READ;
		(void) query_tree_mutator(parsetree, datagrant_mutator, &ctx,
								  QTW_DONT_COPY_QUERY);

		is_write = (parsetree->commandType == CMD_UPDATE ||
					parsetree->commandType == CMD_DELETE);
		parsetree->targetList = (List *)
			mutate_clause((Node *) targetList, &ctx,
						  parsetree->commandType == CMD_UPDATE ?
						  DGM_SET : DGM_READ);
		parsetree->jointree = (FromExpr *)
			mutate_clause((Node *) jointree, &ctx,
						  is_write ? DGM_WHERE_WRITE : DGM_READ);
		parsetree->returningList = (List *)
			mutate_clause((Node *) returningList, &ctx, DGM_RETURNING);

		i = 0;
		foreach(lc, parsetree->rtable)
		{
			RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

			rte->securityQuals = saved_squals[i++];
		}
		parsetree->withCheckOptions = saved_wcos;
	}

	/* Finally attach row conditions and check options (raw values) */
	for (rt_index = 1; rt_index <= nrtes; rt_index++)
	{
		DataGrantRteInfo *info = infos[rt_index];

		if (info == NULL || !info->enforced)
			continue;

		/* the mutator may have replaced the RTE with a copy */
		info->rte = rt_fetch(rt_index, parsetree->rtable);

		if (rt_index == parsetree->resultRelation &&
			parsetree->commandType != CMD_SELECT)
		{
			RTEPermissionInfo *perminfo =
				getRTEPermissionInfo(parsetree->rteperminfos, info->rte);

			add_write_conditions(parsetree, info, perminfo);
		}
		else
		{
			Expr	   *rowqual = get_op(info, DGOP_SELECT)->rowqual;

			if (rowqual)
				info->rte->securityQuals =
					lcons(copyObject(rowqual), info->rte->securityQuals);
		}
	}
}

/*
 * Pre-conditions (security quals: rows failing them are skipped) and
 * post-conditions (check options: new rows failing them are an error) of
 * the result relation of INSERT, UPDATE or DELETE.
 */
static void
add_write_conditions(Query *parsetree, DataGrantRteInfo *info,
					 RTEPermissionInfo *perminfo)
{
	DataGrantOpInfo *sel = get_op(info, DGOP_SELECT);
	DataGrantOpInfo *opinfo;
	Bitmapset  *written;
	List	   *pre = NIL;
	List	   *post = NIL;
	DataGrantOp op;
	int			x;

	switch (parsetree->commandType)
	{
		case CMD_INSERT:
			op = DGOP_INSERT;
			written = perminfo->insertedCols;
			break;
		case CMD_UPDATE:
			op = DGOP_UPDATE;
			written = perminfo->updatedCols;
			break;
		case CMD_DELETE:
			op = DGOP_DELETE;
			written = NULL;
			break;
		default:
			elog(ERROR, "unexpected command type %d on table protected by data grants",
				 (int) parsetree->commandType);
			return;				/* keep compiler quiet */
	}
	opinfo = get_op(info, op);

	/* No privilege at all for the operation is an error (ORA-41900) */
	if (!opinfo->any_grant)
		no_privilege_error(info, op);
	if (op != DGOP_INSERT && !sel->any_grant)
		no_privilege_error(info, DGOP_SELECT);

	/* Row conditions */
	if (op != DGOP_INSERT)
	{
		/* only rows the user can see (W1) and may modify */
		if (sel->rowqual)
			pre = list_append_unique(pre, copyObject(sel->rowqual));
		if (opinfo->grantqual)
			pre = list_append_unique(pre, copyObject(opinfo->grantqual));
	}
	if (op != DGOP_DELETE)
	{
		if (opinfo->grantqual)
			post = list_append_unique(post, copyObject(opinfo->grantqual));
	}

	/* Cell conditions for the written columns */
	x = -1;
	while ((x = bms_next_member(written, x)) >= 0)
	{
		AttrNumber	attno = x + FirstLowInvalidHeapAttributeNumber;
		Expr	   *cond;

		if (attno <= 0 || attno > info->natts)
			continue;
		if (opinfo->colnull[attno])
			cond = (Expr *) makeBoolConst(false, false);
		else if (opinfo->colcond[attno])
			cond = opinfo->colcond[attno];
		else
			continue;

		if (op == DGOP_UPDATE)
			pre = list_append_unique(pre, copyObject(cond));
		post = list_append_unique(post, copyObject(cond));
	}

	if (pre != NIL)
		info->rte->securityQuals = lcons(make_and(pre),
										 info->rte->securityQuals);

	if (post != NIL)
	{
		WithCheckOption *wco = makeNode(WithCheckOption);

		wco->kind = (op == DGOP_INSERT) ?
			WCO_RLS_INSERT_CHECK : WCO_RLS_UPDATE_CHECK;
		wco->relname = pstrdup(info->relname);
		wco->polname = NULL;
		wco->qual = (Node *) make_and(post);
		wco->cascaded = false;
		wco->datagrant = true;
		parsetree->withCheckOptions = lcons(wco, parsetree->withCheckOptions);
	}
}

static void
no_privilege_error(DataGrantRteInfo *info, DataGrantOp op)
{
	ereport(ERROR,
			(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
			 errmsg("permission denied for table %s", info->relname),
			 errdetail("No data grant allows %s on this table.",
					   dgop_name[op])));
}

/*
 * Compute (once) R^op and V_c^op for one RTE.
 */
static DataGrantOpInfo *
get_op(DataGrantRteInfo *info, DataGrantOp op)
{
	DataGrantOpInfo *opinfo = &info->ops[op];
	List	   *grants = NIL;
	List	   *gquals = NIL;
	List	   *sigcache = NIL;
	List	   *filterquals;
	Bitmapset  *kept;
	bool		any_true = false;
	int			ngrants;
	ListCell   *lc;

	if (opinfo->computed)
		return opinfo;
	opinfo->computed = true;

	/* Filters only apply to SELECT */
	filterquals = (op == DGOP_SELECT) ? info->filterquals : NIL;
	kept = (op == DGOP_SELECT) ? info->kept : info->allcols;

	opinfo->colnull = palloc0(sizeof(bool) * (info->natts + 1));
	opinfo->colcond = palloc0(sizeof(Expr *) * (info->natts + 1));

	foreach_ptr(DataGrantEntry, e, info->entries)
	{
		if (e->kind == DATAGRANT_KIND_GRANT && e->cmd == dgop_cmd[op])
			grants = lappend(grants, e);
	}
	ngrants = list_length(grants);
	opinfo->any_grant = (ngrants > 0);

	/* Row condition */
	foreach_ptr(DataGrantEntry, g, grants)
	{
		if (g->qual == NULL)
			any_true = true;
		else
			gquals = lappend(gquals, g->qual);
	}
	if (ngrants == 0)
		opinfo->grantqual = (Expr *) makeBoolConst(false, false);
	else if (!any_true)
		opinfo->grantqual = (list_length(gquals) == 1) ?
			(Expr *) linitial(gquals) : makeBoolExpr(OR_EXPR, gquals, -1);
	opinfo->rowqual = make_and(list_concat(opinfo->grantqual ?
										   list_make1(opinfo->grantqual) : NIL,
										   list_copy(filterquals)));

	/* Column conditions */
	for (int attno = 1; attno <= info->natts; attno++)
	{
		Bitmapset  *sig = NULL;
		Expr	   *cond = NULL;
		bool		found = false;
		int			i;

		if (TupleDescAttr(info->tupdesc, attno - 1)->attisdropped)
			continue;

		if (!bms_is_member(attno, kept) || ngrants == 0)
		{
			opinfo->colnull[attno] = true;
			opinfo->has_masks = true;
			continue;
		}

		i = 0;
		foreach(lc, grants)
		{
			if (bms_is_member(attno, ((DataGrantEntry *) lfirst(lc))->cols))
				sig = bms_add_member(sig, i);
			i++;
		}

		if (bms_is_empty(sig))
		{
			opinfo->colnull[attno] = true;
			opinfo->has_masks = true;
			continue;
		}
		if (bms_num_members(sig) == ngrants)
			continue;			/* covered by every grant: R^op implies V_c */

		foreach(lc, sigcache)
		{
			SigCondition *sc = (SigCondition *) lfirst(lc);

			if (bms_equal(sc->sig, sig))
			{
				cond = sc->cond;
				found = true;
				break;
			}
		}
		if (!found)
		{
			SigCondition *sc = palloc(sizeof(SigCondition));

			cond = column_condition(grants, filterquals, sig);
			sc->sig = sig;
			sc->cond = cond;
			sigcache = lappend(sigcache, sc);
		}

		if (cond)
		{
			opinfo->colcond[attno] = cond;
			opinfo->has_masks = true;
		}
	}

	return opinfo;
}

/*
 * V_c for a signature: OR of the predicates of the covering grants.
 * Returns NULL when V_c is true whenever R^op is, i.e. when a covering
 * grant has no predicate, or when every non-covering grant's predicate
 * (together with the filters) implies V_c.
 */
static Expr *
column_condition(List *grants, List *filterquals, Bitmapset *sig)
{
	List	   *quals = NIL;
	Expr	   *cond;
	ListCell   *lc;
	int			i;

	i = 0;
	foreach(lc, grants)
	{
		DataGrantEntry *g = (DataGrantEntry *) lfirst(lc);

		if (bms_is_member(i++, sig))
		{
			if (g->qual == NULL)
				return NULL;
			quals = lappend(quals, g->qual);
		}
	}
	cond = (list_length(quals) == 1) ? (Expr *) linitial(quals) :
		makeBoolExpr(OR_EXPR, quals, -1);

	i = 0;
	foreach(lc, grants)
	{
		DataGrantEntry *g = (DataGrantEntry *) lfirst(lc);
		List	   *clauses;

		if (bms_is_member(i++, sig))
			continue;
		if (g->qual == NULL)
			return cond;
		clauses = list_concat(make_ands_implicit(g->qual),
							  list_copy(filterquals));
		if (!predicate_implied_by(list_make1(cond), clauses, false))
			return cond;
	}
	return NULL;
}

/* AND of a list of quals (copied); NULL for an empty list */
static Expr *
make_and(List *quals)
{
	if (quals == NIL)
		return NULL;
	if (list_length(quals) == 1)
		return (Expr *) copyObject(linitial(quals));
	return make_andclause((List *) copyObject(quals));
}

/* Set varreturningtype of the level-0 Vars of one RTE (in place) */
typedef struct
{
	int			varno;
	VarReturningType rtype;
} set_returningtype_context;

static bool
set_returningtype_walker(Node *node, set_returningtype_context *ctx)
{
	if (node == NULL)
		return false;
	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;

		if (var->varno == ctx->varno && var->varlevelsup == 0)
			var->varreturningtype = ctx->rtype;
		return false;
	}
	return expression_tree_walker(node, set_returningtype_walker, ctx);
}

/*
 * Copy a condition on the columns of var's RTE so that it reads the same
 * row as "var": same nulling relids (above outer joins) and same row
 * version (OLD/NEW in RETURNING).
 */
static Expr *
prepare_cond(Expr *cond, Var *var)
{
	cond = copyObject(cond);
	if (!bms_is_empty(var->varnullingrels))
		cond = (Expr *) add_nulling_relids((Node *) cond,
										   bms_make_singleton(var->varno),
										   var->varnullingrels);
	if (var->varreturningtype != VAR_RETURNING_DEFAULT)
	{
		set_returningtype_context rctx;

		rctx.varno = var->varno;
		rctx.rtype = var->varreturningtype;
		(void) set_returningtype_walker((Node *) cond, &rctx);
	}
	return cond;
}

static void
unreadable_column_error(DataGrantRteInfo *info, AttrNumber attno)
{
	ereport(ERROR,
			(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
			 errmsg("column \"%s\" of table \"%s\" is not readable under data grants",
					get_attname(info->relid, attno, false), info->relname),
			 errdetail("A data modification statement cannot read, in its WHERE clause or SET expressions, a column the data grants do not allow to read.")));
}

/*
 * Replacement for a column Var (varlevelsup 0) of a protected RTE, read in
 * the clause given by ctx->mode.
 */
static Node *
mask_column_var(datagrant_mutator_context *ctx, DataGrantRteInfo *info,
				Var *var)
{
	DataGrantOpInfo *sel = get_op(info, DGOP_SELECT);
	AttrNumber	attno = var->varattno;
	Expr	   *cond;
	Expr	   *elseexpr;
	CaseWhen   *when;
	CaseExpr   *caseexpr;

	if (attno <= 0 || attno > info->natts)
		return (Node *) var;	/* system column */

	if (sel->colnull[attno])
	{
		if (ctx->mode == DGM_WHERE_WRITE || ctx->mode == DGM_SET)
			unreadable_column_error(info, attno);
		return (Node *) makeNullConst(var->vartype, var->vartypmod,
									  var->varcollid);
	}

	cond = sel->colcond[attno];

	/*
	 * A row returned by RETURNING is the new version of the row (or the
	 * old one), which did not necessarily pass R^SELECT.
	 */
	if (ctx->mode == DGM_RETURNING && info->rt_index == ctx->result_relation &&
		sel->rowqual)
		cond = cond ? make_and(list_make2(sel->rowqual, cond)) : sel->rowqual;

	if (cond == NULL)
		return (Node *) var;

	if (ctx->mode == DGM_SET)
	{
		/* Computing a new value from a masked cell is an error */
		char	   *colname = psprintf("\"%s\" of table \"%s\"",
									   get_attname(info->relid, attno, false),
									   info->relname);

		elseexpr = (Expr *)
			makeFuncExpr(F_PG_DATAGRANT_UNREADABLE, var->vartype,
						 list_make2(makeConst(TEXTOID, -1,
											  DEFAULT_COLLATION_OID, -1,
											  CStringGetTextDatum(colname),
											  false, false),
									makeNullConst(var->vartype,
												  var->vartypmod,
												  var->varcollid)),
						 var->varcollid, InvalidOid, COERCE_EXPLICIT_CALL);
	}
	else
		elseexpr = (Expr *) makeNullConst(var->vartype, var->vartypmod,
										  var->varcollid);

	when = makeNode(CaseWhen);
	when->expr = prepare_cond(cond, var);
	when->result = (Expr *) var;
	when->location = -1;

	caseexpr = makeNode(CaseExpr);
	caseexpr->casetype = var->vartype;
	caseexpr->casecollid = var->varcollid;
	caseexpr->arg = NULL;
	caseexpr->args = list_make1(when);
	caseexpr->defresult = elseexpr;
	caseexpr->location = var->location;

	return (Node *) caseexpr;
}

/*
 * Masked replacement for a whole-row Var (varlevelsup 0): a ROW() of the
 * masked columns.  Above an outer join, a null-extended row must stay NULL
 * rather than become ROW(NULL, ...), which we detect with ctid.
 */
static Node *
mask_wholerow_var(datagrant_mutator_context *ctx, DataGrantRteInfo *info,
				  Var *var)
{
	List	   *fields;
	RowExpr    *rowexpr;
	ListCell   *lc;
	Var		   *ctidvar;
	NullTest   *nulltest;
	CaseWhen   *when;
	CaseExpr   *caseexpr;

	expandRTE(info->rte, var->varno, 0, var->varreturningtype,
			  var->location, true, NULL, &fields);

	rowexpr = makeNode(RowExpr);
	rowexpr->args = NIL;
	rowexpr->row_typeid = var->vartype;
	rowexpr->row_format = COERCE_IMPLICIT_CAST;
	rowexpr->colnames = NIL;
	rowexpr->location = var->location;
	foreach(lc, fields)
	{
		Node	   *field = lfirst(lc);

		if (field && IsA(field, Var))
		{
			Var		   *fvar = (Var *) field;

			fvar->varnullingrels = bms_copy(var->varnullingrels);
			field = mask_column_var(ctx, info, fvar);
		}
		rowexpr->args = lappend(rowexpr->args, field);
	}

	if (bms_is_empty(var->varnullingrels))
		return (Node *) rowexpr;

	ctidvar = makeVar(var->varno, SelfItemPointerAttributeNumber, TIDOID,
					  -1, InvalidOid, 0);
	ctidvar->varnullingrels = bms_copy(var->varnullingrels);

	nulltest = makeNode(NullTest);
	nulltest->arg = (Expr *) ctidvar;
	nulltest->nulltesttype = IS_NULL;
	nulltest->argisrow = false;
	nulltest->location = -1;

	when = makeNode(CaseWhen);
	when->expr = (Expr *) nulltest;
	when->result = (Expr *) makeNullConst(var->vartype, -1, InvalidOid);
	when->location = -1;

	caseexpr = makeNode(CaseExpr);
	caseexpr->casetype = var->vartype;
	caseexpr->casecollid = InvalidOid;
	caseexpr->arg = NULL;
	caseexpr->args = list_make1(when);
	caseexpr->defresult = (Expr *) rowexpr;
	caseexpr->location = var->location;

	return (Node *) caseexpr;
}

/*
 * Replacement for is_column_authorized(var [, op]), var at varlevelsup 0.
 */
static Node *
column_authorized_expr(datagrant_mutator_context *ctx,
					   DataGrantRteInfo *info, Var *var, DataGrantOp op)
{
	AttrNumber	attno = var->varattno;
	DataGrantOpInfo *opinfo;
	Expr	   *cond;
	BooleanTest *bt;

	if (attno == InvalidAttrNumber)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("argument of is_column_authorized must be a single column")));

	if (!info->enforced || attno < 0 || attno > info->natts)
		return (Node *) makeBoolConst(true, false);

	opinfo = get_op(info, op);
	if (opinfo->colnull[attno])
		return (Node *) makeBoolConst(false, false);

	cond = opinfo->colcond[attno];

	/*
	 * Rows of the query passed R^SELECT, but not necessarily R^op; nor did
	 * the rows returned by RETURNING.
	 */
	if (op != DGOP_SELECT ||
		(ctx->mode == DGM_RETURNING &&
		 info->rt_index == ctx->result_relation))
	{
		if (opinfo->rowqual)
			cond = cond ? make_and(list_make2(opinfo->rowqual, cond)) :
				opinfo->rowqual;
	}

	if (cond == NULL)
		return (Node *) makeBoolConst(true, false);

	/* A NULL predicate result means "not authorized" */
	bt = makeNode(BooleanTest);
	bt->arg = prepare_cond(cond, var);
	bt->booltesttype = IS_TRUE;
	bt->location = -1;
	return (Node *) bt;
}

static DataGrantRteInfo *
lookup_info(datagrant_mutator_context *ctx, Var *var)
{
	if (var->varlevelsup != ctx->sublevels_up ||
		var->varno < 1 || var->varno > ctx->nrtes)
		return NULL;
	return ctx->infos[var->varno];
}

static DataGrantOp
parse_op_arg(Node *arg)
{
	char	   *opname;

	if (arg == NULL || !IsA(arg, Const) || ((Const *) arg)->constisnull ||
		((Const *) arg)->consttype != TEXTOID)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("second argument of is_column_authorized must be a constant: SELECT, INSERT or UPDATE")));
	opname = TextDatumGetCString(((Const *) arg)->constvalue);
	if (pg_strcasecmp(opname, "select") == 0)
		return DGOP_SELECT;
	if (pg_strcasecmp(opname, "insert") == 0)
		return DGOP_INSERT;
	if (pg_strcasecmp(opname, "update") == 0)
		return DGOP_UPDATE;
	ereport(ERROR,
			(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
			 errmsg("invalid operation \"%s\" for is_column_authorized", opname),
			 errhint("Valid operations are SELECT, INSERT and UPDATE.")));
	return DGOP_SELECT;			/* keep compiler quiet */
}

/*
 * If "arg" is a Var (possibly under a no-op RelabelType) of a column that
 * is partially readable at this level, return the Var; else NULL.
 */
static Var *
partially_masked_var(datagrant_mutator_context *ctx, Node *arg)
{
	Var		   *var;
	DataGrantRteInfo *info;
	DataGrantOpInfo *sel;

	while (arg && IsA(arg, RelabelType))
		arg = (Node *) ((RelabelType *) arg)->arg;
	if (arg == NULL || !IsA(arg, Var))
		return NULL;
	var = (Var *) arg;
	if (var->varattno <= 0 || var->varreturningtype != VAR_RETURNING_DEFAULT)
		return NULL;
	info = lookup_info(ctx, var);
	if (info == NULL || !info->enforced || var->varattno > info->natts)
		return NULL;
	sel = get_op(info, DGOP_SELECT);
	if (sel->colnull[var->varattno] || sel->colcond[var->varattno] == NULL)
		return NULL;
	return var;
}

/*
 * Core of OPT-2.  Given a strict, leakproof operator p(..., m(c), ...) whose
 * argument is directly a partially readable column c, rebuild p with the raw
 * column(s) restored and append each V_c condition to *conds.  Other
 * arguments are masked as usual (OPT-3).  Returns NULL (leaving *conds
 * untouched) when p is not strict+leakproof or has no partially masked column
 * argument.
 *
 * The caller combines the V_c conditions with the returned node.  Where the
 * node sits relative to its conditions depends on the context: a bare qual
 * uses "V_c AND p(c)", a NOT uses "V_c AND NOT p(c)", and the testexpr of an
 * ANY sublink keeps p(c) as the testexpr while V_c is hoisted out.
 */
static Node *
unmask_operator_core(Node *node, Oid funcid, List *args,
					 datagrant_mutator_context *ctx, List **conds)
{
	List	   *newargs = NIL;
	bool		any = false;
	Node	   *newnode;

	if (!func_strict(funcid) || !get_func_leakproof(funcid))
		return NULL;

	foreach_ptr(Node, arg, args)
	{
		if (partially_masked_var(ctx, arg) != NULL)
			any = true;
	}
	if (!any)
		return NULL;

	foreach_ptr(Node, arg, args)
	{
		Var		   *var = partially_masked_var(ctx, arg);

		if (var != NULL)
		{
			DataGrantRteInfo *info = lookup_info(ctx, var);
			Var		   *var0 = copyObject(var);
			Node	   *cond;

			var0->varlevelsup = 0;
			cond = (Node *) prepare_cond(get_op(info, DGOP_SELECT)->colcond[var->varattno],
										 var0);
			if (var->varlevelsup > 0)
				IncrementVarSublevelsUp(cond, var->varlevelsup, 0);
			*conds = list_append_unique(*conds, cond);
			newargs = lappend(newargs, copyObject(arg));
		}
		else
			newargs = lappend(newargs, datagrant_mutator(arg, ctx));
	}

	if (IsA(node, OpExpr))
	{
		OpExpr	   *op = (OpExpr *) copyObject(node);

		op->args = newargs;
		newnode = (Node *) op;
	}
	else
	{
		ScalarArrayOpExpr *op = (ScalarArrayOpExpr *) copyObject(node);

		op->args = newargs;
		newnode = (Node *) op;
	}

	return newnode;
}

/*
 * Rewrite p(..., m(c), ...) as "V_c AND p(..., c, ...)" in a qual position
 * (OPT-2).  Only valid where a NULL result means the same as false (see
 * mutate_qual).  Returns NULL if not applicable.
 */
static Node *
unmask_operator(Node *node, Oid funcid, List *args,
				datagrant_mutator_context *ctx)
{
	List	   *conds = NIL;
	Node	   *newnode = unmask_operator_core(node, funcid, args, ctx, &conds);

	if (newnode == NULL)
		return NULL;
	return (Node *) make_andclause(lappend(conds, newnode));
}

/*
 * Mutate a qual where only "is it true" matters (WHERE, JOIN ON), applying
 * OPT-2 when enabled.  AND and OR preserve that property for their
 * arguments; anything else (NOT, IS NULL, CASE, function arguments ...)
 * goes through the ordinary masking.
 */
static Node *
mutate_qual(Node *node, datagrant_mutator_context *ctx)
{
	if (node == NULL)
		return NULL;
	if (ctx->mode != DGM_READ && ctx->mode != DGM_WHERE_WRITE)
		return datagrant_mutator(node, ctx);

	if (IsA(node, List))
	{
		List	   *result = NIL;

		foreach_ptr(Node, item, (List *) node)
			result = lappend(result, mutate_qual(item, ctx));
		return (Node *) result;
	}

	if (IsA(node, BoolExpr) &&
		(((BoolExpr *) node)->boolop == AND_EXPR ||
		 ((BoolExpr *) node)->boolop == OR_EXPR))
	{
		BoolExpr   *b = (BoolExpr *) node;
		List	   *args = NIL;

		foreach_ptr(Node, arg, b->args)
			args = lappend(args, mutate_qual(arg, ctx));
		return (Node *) makeBoolExpr(b->boolop, args, b->location);
	}

	/*
	 * NOT p(m(c)) -> V_c AND NOT p(c): the operator is rewritten onto the raw
	 * column and V_c is kept outside the NOT.  V_c must stay outside: folding
	 * it in as NOT (V_c AND p(c)) would select rows where V_c is false.  Only
	 * a plain OpExpr qualifies; "c = ANY (array)" is left masked under NOT
	 * because an empty array would flip the result.
	 */
	if (IsA(node, BoolExpr) && ((BoolExpr *) node)->boolop == NOT_EXPR)
	{
		Node	   *arg = linitial(((BoolExpr *) node)->args);
		List	   *conds = NIL;
		Node	   *newnode = NULL;

		if (IsA(arg, OpExpr))
		{
			OpExpr	   *op = (OpExpr *) arg;

			set_opfuncid(op);
			newnode = unmask_operator_core(arg, op->opfuncid, op->args,
										   ctx, &conds);
		}
		if (newnode != NULL)
			return (Node *) make_andclause(
				lappend(conds, (Node *) make_notclause((Expr *) newnode)));
		/* otherwise fall through to ordinary masking */
	}

	/*
	 * x IN (subselect), i.e. an ANY sublink: rewrite the testexpr comparison
	 * onto the raw column and hoist V_c out, so the planner can still turn it
	 * into a semijoin on the raw column.  V_c does not depend on the subselect
	 * rows, so hoisting it changes nothing.  Only an OpExpr testexpr (what IN
	 * and "= ANY (subselect)" produce) qualifies.
	 */
	if (IsA(node, SubLink) && ((SubLink *) node)->subLinkType == ANY_SUBLINK)
	{
		SubLink    *sl = (SubLink *) node;
		List	   *conds = NIL;
		Node	   *rawtest = NULL;

		if (sl->testexpr != NULL && IsA(sl->testexpr, OpExpr))
		{
			OpExpr	   *op = (OpExpr *) sl->testexpr;

			set_opfuncid(op);
			rawtest = unmask_operator_core(sl->testexpr, op->opfuncid,
										   op->args, ctx, &conds);
		}
		if (rawtest != NULL)
		{
			SubLink    *newsl = (SubLink *) copyObject(sl);

			newsl->testexpr = rawtest;
			newsl->subselect = datagrant_mutator(sl->subselect, ctx);
			return (Node *) make_andclause(lappend(conds, (Node *) newsl));
		}
		/* otherwise fall through to ordinary masking */
	}

	if (IsA(node, OpExpr))
	{
		OpExpr	   *op = (OpExpr *) node;
		Node	   *result;

		set_opfuncid(op);
		result = unmask_operator(node, op->opfuncid, op->args, ctx);
		if (result)
			return result;
	}
	else if (IsA(node, ScalarArrayOpExpr) && ((ScalarArrayOpExpr *) node)->useOr)
	{
		/* "c = ANY (array)": false for an empty array, NULL-safe enough */
		ScalarArrayOpExpr *op = (ScalarArrayOpExpr *) node;
		Node	   *result;

		set_sa_opfuncid(op);
		result = unmask_operator(node, op->opfuncid, op->args, ctx);
		if (result)
			return result;
	}

	return datagrant_mutator(node, ctx);
}

static Node *
datagrant_mutator(Node *node, datagrant_mutator_context *ctx)
{
	if (node == NULL)
		return NULL;

	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;
		DataGrantRteInfo *info = lookup_info(ctx, var);

		if (info && info->enforced &&
			(get_op(info, DGOP_SELECT)->has_masks ||
			 (ctx->mode == DGM_RETURNING &&
			  info->rt_index == ctx->result_relation &&
			  get_op(info, DGOP_SELECT)->rowqual != NULL)))
		{
			Var		   *var0 = copyObject(var);
			Node	   *newnode;

			var0->varlevelsup = 0;
			if (var0->varattno == InvalidAttrNumber)
				newnode = mask_wholerow_var(ctx, info, var0);
			else
				newnode = mask_column_var(ctx, info, var0);

			/* Adjust varlevelsup if the reference is within a sub-query */
			if (var->varlevelsup > 0)
				IncrementVarSublevelsUp(newnode, var->varlevelsup, 0);
			return newnode;
		}
		return (Node *) copyObject(var);
	}

	if (IsA(node, FuncExpr) &&
		(((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED_ANY ||
		 ((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED_ANY_TEXT))
	{
		FuncExpr   *func = (FuncExpr *) node;
		Node	   *arg = linitial(func->args);

		if (arg && IsA(arg, Var))
		{
			Var		   *var = (Var *) arg;
			DataGrantRteInfo *info = lookup_info(ctx, var);

			if (info)
			{
				DataGrantOp op = DGOP_SELECT;
				Var		   *var0 = copyObject(var);
				Node	   *newnode;

				if (list_length(func->args) == 2)
					op = parse_op_arg(lsecond(func->args));

				var0->varlevelsup = 0;
				newnode = column_authorized_expr(ctx, info, var0, op);
				if (var->varlevelsup > 0)
					IncrementVarSublevelsUp(newnode, var->varlevelsup, 0);
				return newnode;
			}
		}
		/* else leave it for an outer query level (or a run-time error) */
	}

	/* WHERE and JOIN ON quals: only "is it true" matters there */
	if (IsA(node, FromExpr))
	{
		FromExpr   *f = (FromExpr *) node;
		FromExpr   *newf = makeNode(FromExpr);

		newf->fromlist = (List *) datagrant_mutator((Node *) f->fromlist, ctx);
		newf->quals = mutate_qual(f->quals, ctx);
		return (Node *) newf;
	}
	if (IsA(node, JoinExpr))
	{
		JoinExpr   *j = (JoinExpr *) node;
		JoinExpr   *newj = makeNode(JoinExpr);

		memcpy(newj, j, sizeof(JoinExpr));
		newj->larg = datagrant_mutator(j->larg, ctx);
		newj->rarg = datagrant_mutator(j->rarg, ctx);
		newj->quals = mutate_qual(j->quals, ctx);
		return (Node *) newj;
	}

	if (IsA(node, Query))
	{
		Query	   *newnode;

		ctx->sublevels_up++;
		newnode = query_tree_mutator((Query *) node, datagrant_mutator,
									 ctx, 0);
		ctx->sublevels_up--;
		return (Node *) newnode;
	}

	return expression_tree_mutator(node, datagrant_mutator, ctx);
}

static Node *
mutate_clause(Node *node, datagrant_mutator_context *ctx, DataGrantMode mode)
{
	DataGrantMode save = ctx->mode;
	Node	   *result;

	ctx->mode = mode;
	result = datagrant_mutator(node, ctx);
	ctx->mode = save;
	return result;
}

static bool
contains_is_column_authorized(Node *node, void *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, FuncExpr) &&
		(((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED_ANY ||
		 ((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED_ANY_TEXT))
		return true;
	if (IsA(node, Query))
		return query_tree_walker((Query *) node,
								 contains_is_column_authorized, context, 0);
	return expression_tree_walker(node, contains_is_column_authorized,
								  context);
}


/*
 * OPT-5: conditions on pulled-up sub-queries.
 *
 * Through a view, a FROM sub-query or an inlinable CTE, the masking is done
 * inside the sub-query and the outer condition references only its output
 * column, so the rewriter cannot apply OPT-2.  Once the planner has pulled
 * the sub-query up, the condition reads p(CASE WHEN V_c THEN c ELSE NULL
 * END, ...) on the base table.  DataGrantUnmaskPulledUpQuals rewrites it as
 * V_c AND p(c, ...), under the same rules as OPT-2 and OPT-4.
 *
 * Only a CASE that is exactly the masking of c under the data grants in
 * force for its RTE qualifies; any other CASE is left alone.
 */
typedef struct
{
	Query	   *parse;
	int			nrtes;
	DataGrantRteInfo **infos;	/* indexed by rtindex, built on demand */
	bool	   *probed;
} pulled_up_context;

static DataGrantRteInfo *
pulled_up_info(pulled_up_context *ctx, int varno)
{
	RangeTblEntry *rte;
	Relation	rel;

	if (varno < 1 || varno > ctx->nrtes)
		return NULL;
	if (ctx->probed[varno])
		return ctx->infos[varno];
	ctx->probed[varno] = true;

	rte = rt_fetch(varno, ctx->parse->rtable);
	if (rte->rtekind != RTE_RELATION || rte->relkind != RELKIND_RELATION)
		return NULL;

	rel = table_open(rte->relid, NoLock);
	if (DataGrantsEnforced(rel, rte_check_user(ctx->parse, rte)))
	{
		DataGrantRteInfo *info = palloc0(sizeof(DataGrantRteInfo));

		info->rte = rte;
		info->rt_index = varno;
		init_enforced_info(info, rel, rte_check_user(ctx->parse, rte));
		ctx->infos[varno] = info;
	}
	table_close(rel, NoLock);
	return ctx->infos[varno];
}

/*
 * If arg (possibly under RelabelType) is the masking of a partially readable
 * column c, return c and set *cond to V_c; otherwise return NULL.
 */
static Var *
pulled_up_masked_column(pulled_up_context *ctx, Node *arg, Node **cond)
{
	CaseExpr   *caseexpr;
	CaseWhen   *when;
	Var		   *var;
	DataGrantRteInfo *info;
	DataGrantOpInfo *sel;

	while (arg && IsA(arg, RelabelType))
		arg = (Node *) ((RelabelType *) arg)->arg;
	if (arg == NULL || !IsA(arg, CaseExpr))
		return NULL;
	caseexpr = (CaseExpr *) arg;
	if (caseexpr->arg != NULL || list_length(caseexpr->args) != 1 ||
		caseexpr->defresult == NULL || !IsA(caseexpr->defresult, Const) ||
		!((Const *) caseexpr->defresult)->constisnull)
		return NULL;
	when = linitial_node(CaseWhen, caseexpr->args);
	if (when->result == NULL || !IsA(when->result, Var))
		return NULL;
	var = (Var *) when->result;
	if (var->varlevelsup != 0 || var->varattno <= 0 ||
		var->varreturningtype != VAR_RETURNING_DEFAULT)
		return NULL;

	info = pulled_up_info(ctx, var->varno);
	if (info == NULL || var->varattno > info->natts)
		return NULL;
	sel = get_op(info, DGOP_SELECT);
	if (sel->colnull[var->varattno] || sel->colcond[var->varattno] == NULL)
		return NULL;
	if (!equal(when->expr, prepare_cond(sel->colcond[var->varattno], var)))
		return NULL;

	*cond = (Node *) copyObject(when->expr);
	return var;
}

/* arg with the masking CASE (under any RelabelType) replaced by var */
static Node *
replace_masked_column(Node *arg, Var *var)
{
	if (IsA(arg, RelabelType))
	{
		RelabelType *r = makeNode(RelabelType);

		memcpy(r, arg, sizeof(RelabelType));
		r->arg = (Expr *) replace_masked_column((Node *) ((RelabelType *) arg)->arg,
												var);
		return (Node *) r;
	}
	return (Node *) copyObject(var);
}

/*
 * Counterpart of unmask_operator_core for a pulled-up condition: rebuild
 * the strict, leakproof operator p on the raw column(s) and append each V_c
 * to *conds.  The other arguments are already masked and are kept as they
 * are.  Returns NULL if not applicable.
 */
static Node *
pulled_up_operator(pulled_up_context *ctx, Node *node, Oid funcid,
				   List *args, List **conds)
{
	List	   *newargs = NIL;
	List	   *newconds = NIL;
	bool		any = false;

	if (!func_strict(funcid) || !get_func_leakproof(funcid))
		return NULL;

	foreach_ptr(Node, arg, args)
	{
		Node	   *cond = NULL;
		Var		   *var = pulled_up_masked_column(ctx, arg, &cond);

		if (var != NULL)
		{
			any = true;
			newconds = list_append_unique(newconds, cond);
			newargs = lappend(newargs, replace_masked_column(arg, var));
		}
		else
			newargs = lappend(newargs, arg);
	}
	if (!any)
		return NULL;

	*conds = list_concat(*conds, newconds);
	if (IsA(node, OpExpr))
	{
		OpExpr	   *op = makeNode(OpExpr);

		memcpy(op, node, sizeof(OpExpr));
		op->args = newargs;
		return (Node *) op;
	}
	else
	{
		ScalarArrayOpExpr *op = makeNode(ScalarArrayOpExpr);

		memcpy(op, node, sizeof(ScalarArrayOpExpr));
		op->args = newargs;
		return (Node *) op;
	}
}

/*
 * Rewrite a WHERE or JOIN ON condition, where only "is it true" matters.
 * Same positions and forms as mutate_qual: below AND / OR, NOT over an
 * operator (V_c stays outside the NOT), and the testexpr of an ANY sublink
 * (V_c hoisted out of the sublink).
 */
static Node *
pulled_up_qual(pulled_up_context *ctx, Node *node)
{
	List	   *conds = NIL;
	Node	   *newnode = NULL;

	if (node == NULL)
		return NULL;

	if (IsA(node, List))
	{
		List	   *result = NIL;

		foreach_ptr(Node, item, (List *) node)
			result = lappend(result, pulled_up_qual(ctx, item));
		return (Node *) result;
	}

	if (IsA(node, BoolExpr))
	{
		BoolExpr   *b = (BoolExpr *) node;

		if (b->boolop == NOT_EXPR)
		{
			Node	   *arg = linitial(b->args);

			if (IsA(arg, OpExpr))
			{
				OpExpr	   *op = (OpExpr *) arg;

				set_opfuncid(op);
				newnode = pulled_up_operator(ctx, arg, op->opfuncid, op->args,
											 &conds);
			}
			if (newnode == NULL)
				return node;
			return (Node *) make_andclause(
				lappend(conds, (Node *) make_notclause((Expr *) newnode)));
		}
		else
		{
			List	   *args = NIL;

			foreach_ptr(Node, arg, b->args)
				args = lappend(args, pulled_up_qual(ctx, arg));
			return (Node *) makeBoolExpr(b->boolop, args, b->location);
		}
	}

	if (IsA(node, SubLink) && ((SubLink *) node)->subLinkType == ANY_SUBLINK)
	{
		SubLink    *sl = (SubLink *) node;
		SubLink    *newsl;

		if (sl->testexpr != NULL && IsA(sl->testexpr, OpExpr))
		{
			OpExpr	   *op = (OpExpr *) sl->testexpr;

			set_opfuncid(op);
			newnode = pulled_up_operator(ctx, sl->testexpr, op->opfuncid,
										 op->args, &conds);
		}
		if (newnode == NULL)
			return node;
		newsl = makeNode(SubLink);
		memcpy(newsl, sl, sizeof(SubLink));
		newsl->testexpr = newnode;
		return (Node *) make_andclause(lappend(conds, newsl));
	}

	if (IsA(node, OpExpr))
	{
		OpExpr	   *op = (OpExpr *) node;

		set_opfuncid(op);
		newnode = pulled_up_operator(ctx, node, op->opfuncid, op->args, &conds);
	}
	else if (IsA(node, ScalarArrayOpExpr) && ((ScalarArrayOpExpr *) node)->useOr)
	{
		ScalarArrayOpExpr *op = (ScalarArrayOpExpr *) node;

		set_sa_opfuncid(op);
		newnode = pulled_up_operator(ctx, node, op->opfuncid, op->args, &conds);
	}
	if (newnode == NULL)
		return node;
	return (Node *) make_andclause(lappend(conds, newnode));
}

static void
pulled_up_jointree(pulled_up_context *ctx, Node *jtnode)
{
	if (jtnode == NULL || IsA(jtnode, RangeTblRef))
		return;
	if (IsA(jtnode, FromExpr))
	{
		FromExpr   *f = (FromExpr *) jtnode;

		foreach_ptr(Node, item, f->fromlist)
			pulled_up_jointree(ctx, item);
		f->quals = pulled_up_qual(ctx, f->quals);
	}
	else if (IsA(jtnode, JoinExpr))
	{
		JoinExpr   *j = (JoinExpr *) jtnode;

		pulled_up_jointree(ctx, j->larg);
		pulled_up_jointree(ctx, j->rarg);
		j->quals = pulled_up_qual(ctx, j->quals);
	}
}

/*
 * DataGrantUnmaskPulledUpQuals
 *		Apply OPT-5 to the jointree conditions of one query level.
 *
 * Called by subquery_planner after pull_up_subqueries, before the
 * conditions are preprocessed.  The rewriter sets hasRowSecurity on every
 * query level it masks, and pull-up propagates it to the parent, so other
 * queries are skipped cheaply.
 */
void
DataGrantUnmaskPulledUpQuals(Query *parse)
{
	pulled_up_context ctx;

	if (!parse->hasRowSecurity || parse->jointree == NULL)
		return;

	ctx.parse = parse;
	ctx.nrtes = list_length(parse->rtable);
	ctx.infos = palloc0(sizeof(DataGrantRteInfo *) * (ctx.nrtes + 1));
	ctx.probed = palloc0(sizeof(bool) * (ctx.nrtes + 1));
	pulled_up_jointree(&ctx, (Node *) parse->jointree);
}
