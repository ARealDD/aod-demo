/*-------------------------------------------------------------------------
 *
 * datagrant.h
 *	  Data grants and data filters (cell-level access control).
 *
 * src/include/commands/datagrant.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef DATAGRANT_H
#define DATAGRANT_H

#include "nodes/bitmapset.h"
#include "nodes/parsenodes.h"
#include "nodes/primnodes.h"
#include "utils/relcache.h"

/* A data grant or filter that applies to the current user */
typedef struct DataGrantEntry
{
	char	   *name;
	char		kind;			/* DATAGRANT_KIND_GRANT or _FILTER */
	char		cmd;			/* ACL_xxx_CHR, or DATAGRANT_CMD_ALL */
	Bitmapset  *cols;			/* covered (grant) / kept (filter) attnums */
	Expr	   *qual;			/* row predicate, Vars numbered 1; NULL = true */
} DataGrantEntry;

extern void CreateDataGrant(CreateDataGrantStmt *stmt);
extern void DropDataGrant(DropDataGrantStmt *stmt);
extern void CreateDataRole(CreateDataRoleStmt *stmt);
extern void DropDataRole(DropDataRoleStmt *stmt);
extern bool DataGrantsEnforced(Relation rel, Oid user_id);
extern List *GetDataGrantsForUser(Relation rel, Oid user_id);
extern void RemoveDataGrantById(Oid grantoid);
extern bool DataGrantPredicateUsesColumn(Oid grantoid, AttrNumber attnum);

#endif							/* DATAGRANT_H */
