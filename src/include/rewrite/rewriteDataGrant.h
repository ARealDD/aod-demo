/*-------------------------------------------------------------------------
 *
 * rewriteDataGrant.h
 *	  Enforcement of data grants (cell-level access control) in the rewriter.
 *
 * src/include/rewrite/rewriteDataGrant.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef REWRITEDATAGRANT_H
#define REWRITEDATAGRANT_H

#include "nodes/parsenodes.h"

extern void ApplyDataGrants(Query *parsetree);
extern void DataGrantUnmaskPulledUpQuals(Query *parse);

#endif							/* REWRITEDATAGRANT_H */
