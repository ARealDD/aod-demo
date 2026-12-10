/*-------------------------------------------------------------------------
 *
 * pg_trusted_issuer.h
 *	  definition of the "trusted issuer" system catalog (pg_trusted_issuer)
 *
 * A trusted issuer is an identity provider whose tokens the server accepts.
 * Each entry says where to fetch its public keys, which audience the access
 * token must be addressed to, which claims carry the data role names and the
 * end user identity, which claims are copied into the context, and the
 * longest token lifetime the issuer may hand out.
 *
 * src/include/catalog/pg_trusted_issuer.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_TRUSTED_ISSUER_H
#define PG_TRUSTED_ISSUER_H

#include "catalog/genbki.h"
#include "catalog/pg_trusted_issuer_d.h"	/* IWYU pragma: export */

/* ----------------
 *		pg_trusted_issuer definition.  cpp turns this into
 *		typedef struct FormData_pg_trusted_issuer
 * ----------------
 */
CATALOG(pg_trusted_issuer,9305,TrustedIssuerRelationId)
{
	Oid			oid;			/* oid */
	NameData	role_claim BKI_FORCE_NOT_NULL;	/* claim holding the data role names */
	NameData	user_claim BKI_FORCE_NOT_NULL;	/* claim holding the end user identity */
	int32		maxtokenlifetime BKI_FORCE_NOT_NULL;	/* seconds */
	int32		jwks_ttl BKI_FORCE_NOT_NULL BKI_DEFAULT(300);	/* seconds a key set is used */
	bool		enforce_exp BKI_FORCE_NOT_NULL BKI_DEFAULT(t);	/* a token must carry exp */
	bool		enforce_aud BKI_FORCE_NOT_NULL BKI_DEFAULT(t);	/* an access token must carry aud */

#ifdef CATALOG_VARLEN
	text		iss BKI_FORCE_NOT_NULL; /* issuer identifier, unique */
	text		jwks_uri BKI_FORCE_NOT_NULL;	/* where to fetch the public keys */
	text		aud BKI_FORCE_NOT_NULL; /* expected audience of access tokens */
	text		claims[1];		/* claim keys copied into the context */
	text		app_claim;		/* claim that must equal client_id; NULL = off */
#endif
} FormData_pg_trusted_issuer;

/* ----------------
 *		Form_pg_trusted_issuer corresponds to a pointer to a row with
 *		the format of pg_trusted_issuer relation.
 * ----------------
 */
typedef FormData_pg_trusted_issuer *Form_pg_trusted_issuer;

DECLARE_TOAST(pg_trusted_issuer, 9306, 9307);

DECLARE_UNIQUE_INDEX_PKEY(pg_trusted_issuer_oid_index, 9308, TrustedIssuerOidIndexId, pg_trusted_issuer, btree(oid oid_ops));
DECLARE_UNIQUE_INDEX(pg_trusted_issuer_iss_index, 9309, TrustedIssuerIssIndexId, pg_trusted_issuer, btree(iss text_ops));

MAKE_SYSCACHE(TRUSTEDISSUERISS, pg_trusted_issuer_iss_index, 16);
MAKE_SYSCACHE(TRUSTEDISSUEROID, pg_trusted_issuer_oid_index, 16);

#endif							/* PG_TRUSTED_ISSUER_H */
