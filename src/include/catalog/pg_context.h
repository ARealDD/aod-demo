/*-------------------------------------------------------------------------
 *
 * pg_context.h
 *	  definition of the "identity context" system catalog (pg_context)
 *
 * Records the content of an identity context.  Rows are only ever appended:
 * the content is written when a connection's tokens are submitted, and the
 * content ID is derived from the normalized content, so the same content
 * always gets the same ID.  Raw tokens are never stored.
 *
 * src/include/catalog/pg_context.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_CONTEXT_H
#define PG_CONTEXT_H

#include "catalog/genbki.h"
#include "catalog/pg_context_d.h"	/* IWYU pragma: export */

/* ----------------
 *		pg_context definition.  cpp turns this into
 *		typedef struct FormData_pg_context
 * ----------------
 */
CATALOG(pg_context,9310,ContextRelationId)
{
	Oid			oid;			/* oid */

#ifdef CATALOG_VARLEN
	text		ctxid BKI_FORCE_NOT_NULL;	/* content ID */
	text		ctxissuer BKI_FORCE_NOT_NULL;	/* effective token issuer */
	text		ctxsubject BKI_FORCE_NOT_NULL;	/* end user or client */
	text		ctxroles[1];	/* enabled data roles */
	text		ctxclaims;		/* included claims, as JSON */
#endif
} FormData_pg_context;

/* ----------------
 *		Form_pg_context corresponds to a pointer to a row with
 *		the format of pg_context relation.
 * ----------------
 */
typedef FormData_pg_context *Form_pg_context;

DECLARE_TOAST(pg_context, 9316, 9317);

DECLARE_UNIQUE_INDEX_PKEY(pg_context_oid_index, 9318, ContextOidIndexId, pg_context, btree(oid oid_ops));
DECLARE_INDEX(pg_context_ctxid_index, 9319, ContextIdIndexId, pg_context, btree(ctxid text_ops));

#endif							/* PG_CONTEXT_H */
