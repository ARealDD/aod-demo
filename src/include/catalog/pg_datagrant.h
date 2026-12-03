/*-------------------------------------------------------------------------
 *
 * pg_datagrant.h
 *	  definition of the "data grant" system catalog (pg_datagrant)
 *
 * A data grant authorizes an operation (SELECT, INSERT, UPDATE, DELETE) on
 * a set of columns of a table, for the rows satisfying a predicate (an
 * "authorized rectangle": rows x columns).  A grant naming several
 * operations is stored as one row per operation, sharing name and predicate.
 * A data filter narrows the rows and columns that data grants authorize for
 * SELECT (as in Oracle, a filter only supports SELECT).  Grants combine with OR, filters with AND.  This models
 * Oracle Deep Data Security's Data Grants; see
 * src/backend/rewrite/rewriteDataGrant.c.
 *
 * src/include/catalog/pg_datagrant.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_DATAGRANT_H
#define PG_DATAGRANT_H

#include "catalog/genbki.h"
#include "catalog/pg_datagrant_d.h"	/* IWYU pragma: export */

/* ----------------
 *		pg_datagrant definition. cpp turns this into
 *		typedef struct FormData_pg_datagrant
 * ----------------
 */
CATALOG(pg_datagrant,9291,DataGrantRelationId)
{
	Oid			oid;			/* oid */
	NameData	dgname;			/* grant name, unique per table */
	Oid			dgrelid BKI_LOOKUP(pg_class);	/* protected table */
	char		dgkind;			/* DATAGRANT_KIND_xxx */
	char		dgcmd;			/* ACL_{SELECT,INSERT,UPDATE,DELETE}_CHR for
								 * grants, '*' for filters */
	Oid			dgrole BKI_LOOKUP_OPT(pg_authid);	/* grantee; 0 = PUBLIC */
	bool		dgexcept;		/* dgcols lists excluded columns */

#ifdef CATALOG_VARLEN
	int16		dgcols[1];		/* column numbers; NULL = all columns */
	pg_node_tree dgqual;		/* row predicate; NULL = true */
#endif
} FormData_pg_datagrant;

/* ----------------
 *		Form_pg_datagrant corresponds to a pointer to a row with
 *		the format of pg_datagrant relation.
 * ----------------
 */
typedef FormData_pg_datagrant *Form_pg_datagrant;

DECLARE_TOAST(pg_datagrant, 9292, 9293);

DECLARE_UNIQUE_INDEX_PKEY(pg_datagrant_oid_index, 9294, DataGrantOidIndexId, pg_datagrant, btree(oid oid_ops));
DECLARE_UNIQUE_INDEX(pg_datagrant_dgrelid_dgname_dgcmd_index, 9295, DataGrantRelidNameIndexId, pg_datagrant, btree(dgrelid oid_ops, dgname name_ops, dgcmd char_ops, dgrole oid_ops));

#ifdef EXPOSE_TO_CLIENT_CODE

#define DATAGRANT_KIND_GRANT	'g'		/* authorizes rows x columns */
#define DATAGRANT_KIND_FILTER	'f'		/* narrows what grants authorize */

#define DATAGRANT_CMD_ALL		'*'		/* dgcmd of a filter: all operations */

#endif							/* EXPOSE_TO_CLIENT_CODE */

#endif							/* PG_DATAGRANT_H */
