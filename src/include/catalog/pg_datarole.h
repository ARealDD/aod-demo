/*-------------------------------------------------------------------------
 *
 * pg_datarole.h
 *	  definition of the "data role" system catalog (pg_datarole)
 *
 * A data role is an authorization principal for data grants.  It is not a
 * database role: it cannot log in, cannot own objects, and is never granted
 * to or from a database role.  Data roles have their own naming space, so a
 * data role may share its name with a database role without either affecting
 * the other.  See src/backend/commands/datagrant.c.
 *
 * src/include/catalog/pg_datarole.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_DATAROLE_H
#define PG_DATAROLE_H

#include "catalog/genbki.h"
#include "catalog/pg_datarole_d.h"	/* IWYU pragma: export */

/* ----------------
 *		pg_datarole definition.  cpp turns this into
 *		typedef struct FormData_pg_datarole
 * ----------------
 */
CATALOG(pg_datarole,9302,DataRoleRelationId)
{
	Oid			oid;			/* oid */
	NameData	drname BKI_FORCE_NOT_NULL;	/* data role name, unique */
} FormData_pg_datarole;

/* ----------------
 *		Form_pg_datarole corresponds to a pointer to a row with
 *		the format of pg_datarole relation.
 * ----------------
 */
typedef FormData_pg_datarole *Form_pg_datarole;

DECLARE_UNIQUE_INDEX_PKEY(pg_datarole_oid_index, 9303, DataRoleOidIndexId, pg_datarole, btree(oid oid_ops));
DECLARE_UNIQUE_INDEX(pg_datarole_drname_index, 9304, DataRoleNameIndexId, pg_datarole, btree(drname name_ops));

MAKE_SYSCACHE(DATAROLENAME, pg_datarole_drname_index, 32);
MAKE_SYSCACHE(DATAROLEOID, pg_datarole_oid_index, 32);

#endif							/* PG_DATAROLE_H */
