/*-------------------------------------------------------------------------
 *
 * rewriteDataGrant.c
 *	  Enforcement of data grants (cell-level access control) in the rewriter.
 *
 * For a table T protected by data grants, the current user sees a "table
 * with holes":
 *
 *		row visible		R(r)   = (OR_i P_i(r)) AND (AND_j Q_j(r))
 *		column visible	V_c(r) = OR { P_i(r) : c in C_i }
 *		cell visible	R(r) AND V_c(r) AND c in (INTERSECT_j C'_j)
 *
 * where grant i authorizes columns C_i on rows satisfying P_i, and filter j
 * keeps columns C'_j on rows satisfying Q_j.  Unauthorized cells read as
 * NULL.  The union of the authorized rectangles is thus projected column by
 * column: there is a single row set (R), and each column only differs in
 * its visibility condition.
 *
 * Implementation: R is added to the RTE's securityQuals (the same channel
 * as row-level security, so the planner evaluates it before any leaky user
 * qual), and every reference to a column of T anywhere in the query is
 * replaced by "CASE WHEN V_c THEN c END".  Masking thus happens when the
 * value is read from the table, so WHERE, JOIN, ORDER BY, GROUP BY etc. only
 * ever see masked values.  Grant predicates themselves are evaluated on the
 * raw values.
 *
 * Columns are grouped by "signature" (the set of grants covering them):
 * a column covered by all grants needs no masking (R implies V_c), a column
 * covered by none becomes a NULL constant, and a column whose condition is
 * implied by every other grant's predicate (predicate_implied_by) needs no
 * masking either.
 *
 * is_column_authorized(t.c) is replaced by V_c (or a constant).
 *
 * src/backend/rewrite/rewriteDataGrant.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/sysattr.h"
#include "access/table.h"
#include "catalog/pg_datagrant.h"
#include "catalog/pg_type.h"
#include "commands/datagrant.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/optimizer.h"
#include "parser/parse_relation.h"
#include "rewrite/rewriteDataGrant.h"
#include "rewrite/rewriteManip.h"
#include "utils/fmgroids.h"
#include "utils/rel.h"


/* Per-RTE masking information */
typedef struct DataGrantRteInfo
{
	RangeTblEntry *rte;
	bool		enforced;		/* data grants restrict this RTE */
	bool		has_masks;		/* some column needs masking */
	int			natts;
	bool	   *colnull;		/* [1..natts]: column fully unauthorized */
	Expr	  **colcond;		/* [1..natts]: V_c, NULL if always visible */
	Expr	   *rowqual;		/* R, NULL if no row restriction */
} DataGrantRteInfo;

typedef struct
{
	DataGrantRteInfo **infos;	/* indexed by rtindex */
	int			nrtes;
	int			sublevels_up;
} datagrant_mutator_context;

/* Column condition cache entry, keyed by signature */
typedef struct
{
	Bitmapset  *sig;
	Expr	   *cond;
} SigCondition;


static void build_rte_info(DataGrantRteInfo *info, Relation rel,
						   int rt_index, Oid user_id);
static Expr *column_condition(List *grants, List *filterquals,
							  Bitmapset *sig);
static Node *mask_column_var(DataGrantRteInfo *info, Var *var);
static Node *mask_wholerow_var(DataGrantRteInfo *info, Var *var);
static Node *column_authorized_expr(DataGrantRteInfo *info, Var *var);
static Node *datagrant_mutator(Node *node, datagrant_mutator_context *ctx);
static bool contains_is_column_authorized(Node *node, void *context);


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
		infos[rt_index] = info;
		any_rel = true;

		if (rte->relkind != RELKIND_RELATION)
			continue;

		rel = table_open(rte->relid, NoLock);
		if (RelationHasDataGrantsOnly(rel))
		{
			/* The result depends on the user: force re-rewrite on change */
			parsetree->hasRowSecurity = true;

			user_id = GetUserId();
			if (rte->perminfoindex != 0)
			{
				RTEPermissionInfo *perminfo =
					getRTEPermissionInfo(parsetree->rteperminfos, rte);

				if (OidIsValid(perminfo->checkAsUser))
					user_id = perminfo->checkAsUser;
			}

			if (DataGrantsEnforced(rel, user_id))
			{
				if (rt_index == parsetree->resultRelation ||
					rt_index == parsetree->mergeTargetRelation)
					ereport(ERROR,
							(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
							 errmsg("data modification is not supported on table \"%s\" protected by data grants",
									RelationGetRelationName(rel))));

				build_rte_info(info, rel, rt_index, user_id);
				info->enforced = true;
				any_masks |= info->has_masks;
			}
		}
		table_close(rel, NoLock);
	}

	if (!any_rel)
		return;

	if (any_masks ||
		query_tree_walker(parsetree, contains_is_column_authorized, NULL, 0))
	{
		datagrant_mutator_context ctx;
		List	  **saved;
		int			i;

		/*
		 * Security quals already attached to this level's RTEs are policies
		 * and must see raw values: detach them while mutating.
		 */
		saved = palloc(sizeof(List *) * nrtes);
		i = 0;
		foreach(lc, parsetree->rtable)
		{
			RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

			saved[i++] = rte->securityQuals;
			rte->securityQuals = NIL;
		}

		ctx.infos = infos;
		ctx.nrtes = nrtes;
		ctx.sublevels_up = 0;
		(void) query_tree_mutator(parsetree, datagrant_mutator, &ctx,
								  QTW_DONT_COPY_QUERY);

		i = 0;
		foreach(lc, parsetree->rtable)
		{
			RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

			rte->securityQuals = saved[i++];
		}
	}

	/* Finally attach the row conditions, which see raw values too */
	rt_index = 0;
	foreach(lc, parsetree->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);
		DataGrantRteInfo *info = infos[++rt_index];

		if (info && info->enforced && info->rowqual)
			rte->securityQuals = list_concat(list_make1(info->rowqual),
											 rte->securityQuals);
	}
}

/*
 * Compute R and V_c for one RTE.
 */
static void
build_rte_info(DataGrantRteInfo *info, Relation rel, int rt_index,
			   Oid user_id)
{
	TupleDesc	tupdesc = RelationGetDescr(rel);
	List	   *entries;
	List	   *grants = NIL;
	List	   *filterquals = NIL;
	List	   *rowconds = NIL;
	List	   *sigcache = NIL;
	Bitmapset  *kept = NULL;
	int			ngrants;
	ListCell   *lc;

	info->natts = tupdesc->natts;
	info->colnull = palloc0(sizeof(bool) * (info->natts + 1));
	info->colcond = palloc0(sizeof(Expr *) * (info->natts + 1));

	for (int i = 0; i < tupdesc->natts; i++)
	{
		if (!TupleDescAttr(tupdesc, i)->attisdropped)
			kept = bms_add_member(kept, i + 1);
	}

	entries = GetDataGrantsForUser(rel, user_id);
	foreach(lc, entries)
	{
		DataGrantEntry *e = (DataGrantEntry *) lfirst(lc);

		if (e->qual)
			ChangeVarNodes((Node *) e->qual, 1, rt_index, 0);

		if (e->kind == DATAGRANT_KIND_GRANT)
			grants = lappend(grants, e);
		else
		{
			kept = bms_intersect(kept, e->cols);
			if (e->qual)
				filterquals = lappend(filterquals, e->qual);
		}
	}
	ngrants = list_length(grants);

	/* Row condition R */
	if (ngrants == 0)
		rowconds = list_make1(makeBoolConst(false, false));
	else
	{
		List	   *gquals = NIL;
		bool		any_true = false;

		foreach(lc, grants)
		{
			DataGrantEntry *g = (DataGrantEntry *) lfirst(lc);

			if (g->qual == NULL)
				any_true = true;
			else
				gquals = lappend(gquals, g->qual);
		}
		if (!any_true)
			rowconds = list_make1(list_length(gquals) == 1 ?
								  linitial(gquals) :
								  makeBoolExpr(OR_EXPR, gquals, -1));
	}
	rowconds = list_concat(rowconds, filterquals);
	if (rowconds != NIL)
		info->rowqual = (list_length(rowconds) == 1) ?
			(Expr *) linitial(rowconds) : make_andclause(rowconds);

	/* Column conditions V_c */
	for (int attno = 1; attno <= info->natts; attno++)
	{
		Bitmapset  *sig = NULL;
		Expr	   *cond = NULL;
		bool		found = false;
		int			i;

		if (TupleDescAttr(tupdesc, attno - 1)->attisdropped)
			continue;

		if (!bms_is_member(attno, kept) || ngrants == 0)
		{
			info->colnull[attno] = true;
			info->has_masks = true;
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
			info->colnull[attno] = true;
			info->has_masks = true;
			continue;
		}
		if (bms_num_members(sig) == ngrants)
			continue;			/* covered by every grant: R implies V_c */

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
			info->colcond[attno] = cond;
			info->has_masks = true;
		}
	}
}

/*
 * V_c for a signature: OR of the predicates of the covering grants.
 * Returns NULL when V_c is true on every visible row, i.e. when a covering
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

/*
 * Masked replacement for a column Var (varlevelsup 0) of a protected RTE.
 */
static Node *
mask_column_var(DataGrantRteInfo *info, Var *var)
{
	AttrNumber	attno = var->varattno;
	Expr	   *cond;
	CaseWhen   *when;
	CaseExpr   *caseexpr;

	if (attno <= 0 || attno > info->natts)
		return (Node *) var;	/* system column */

	if (info->colnull[attno])
		return (Node *) makeNullConst(var->vartype, var->vartypmod,
									  var->varcollid);

	if (info->colcond[attno] == NULL)
		return (Node *) var;

	/*
	 * The condition reads columns of the same RTE; above an outer join they
	 * must carry the same nulling relids as the Var being replaced.
	 */
	cond = copyObject(info->colcond[attno]);
	if (!bms_is_empty(var->varnullingrels))
		cond = (Expr *) add_nulling_relids((Node *) cond,
										   bms_make_singleton(var->varno),
										   var->varnullingrels);

	when = makeNode(CaseWhen);
	when->expr = cond;
	when->result = (Expr *) var;
	when->location = -1;

	caseexpr = makeNode(CaseExpr);
	caseexpr->casetype = var->vartype;
	caseexpr->casecollid = var->varcollid;
	caseexpr->arg = NULL;
	caseexpr->args = list_make1(when);
	caseexpr->defresult = (Expr *) makeNullConst(var->vartype,
												 var->vartypmod,
												 var->varcollid);
	caseexpr->location = var->location;

	return (Node *) caseexpr;
}

/*
 * Masked replacement for a whole-row Var (varlevelsup 0): a ROW() of the
 * masked columns.  Above an outer join, a null-extended row must stay NULL
 * rather than become ROW(NULL, ...), which we detect with ctid.
 */
static Node *
mask_wholerow_var(DataGrantRteInfo *info, Var *var)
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
			field = mask_column_var(info, fvar);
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
 * Replacement for is_column_authorized(var), var at varlevelsup 0.
 */
static Node *
column_authorized_expr(DataGrantRteInfo *info, Var *var)
{
	AttrNumber	attno = var->varattno;
	Expr	   *cond;
	BooleanTest *bt;

	if (attno == InvalidAttrNumber)
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("argument of is_column_authorized must be a single column")));

	if (!info->enforced || attno < 0 || attno > info->natts)
		return (Node *) makeBoolConst(true, false);
	if (info->colnull[attno])
		return (Node *) makeBoolConst(false, false);
	if (info->colcond[attno] == NULL)
		return (Node *) makeBoolConst(true, false);

	cond = copyObject(info->colcond[attno]);
	if (!bms_is_empty(var->varnullingrels))
		cond = (Expr *) add_nulling_relids((Node *) cond,
										   bms_make_singleton(var->varno),
										   var->varnullingrels);

	/* A NULL predicate result means "not authorized" */
	bt = makeNode(BooleanTest);
	bt->arg = cond;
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

static Node *
datagrant_mutator(Node *node, datagrant_mutator_context *ctx)
{
	if (node == NULL)
		return NULL;

	if (IsA(node, Var))
	{
		Var		   *var = (Var *) node;
		DataGrantRteInfo *info = lookup_info(ctx, var);

		if (info && info->has_masks)
		{
			Var		   *var0 = copyObject(var);
			Node	   *newnode;

			var0->varlevelsup = 0;
			if (var0->varattno == InvalidAttrNumber)
				newnode = mask_wholerow_var(info, var0);
			else
				newnode = mask_column_var(info, var0);

			/* Adjust varlevelsup if the reference is within a sub-query */
			if (var->varlevelsup > 0)
				IncrementVarSublevelsUp(newnode, var->varlevelsup, 0);
			return newnode;
		}
		return (Node *) copyObject(var);
	}

	if (IsA(node, FuncExpr) &&
		((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED)
	{
		FuncExpr   *func = (FuncExpr *) node;
		Node	   *arg = (list_length(func->args) == 1) ?
			linitial(func->args) : NULL;

		if (arg && IsA(arg, Var))
		{
			Var		   *var = (Var *) arg;
			DataGrantRteInfo *info = lookup_info(ctx, var);

			if (info)
			{
				Var		   *var0 = copyObject(var);
				Node	   *newnode;

				var0->varlevelsup = 0;
				newnode = column_authorized_expr(info, var0);
				if (var->varlevelsup > 0)
					IncrementVarSublevelsUp(newnode, var->varlevelsup, 0);
				return newnode;
			}
		}
		/* else leave it for an outer query level (or a run-time error) */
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

static bool
contains_is_column_authorized(Node *node, void *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, FuncExpr) &&
		((FuncExpr *) node)->funcid == F_IS_COLUMN_AUTHORIZED)
		return true;
	if (IsA(node, Query))
		return query_tree_walker((Query *) node,
								 contains_is_column_authorized, context, 0);
	return expression_tree_walker(node, contains_is_column_authorized,
								  context);
}
