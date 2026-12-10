/*-------------------------------------------------------------------------
 *
 * identity.c
 *	  Trusted issuers: registration, modification and removal.
 *
 * A trusted issuer is an identity provider whose tokens the server accepts.
 * Its entry in pg_trusted_issuer says where to fetch the public keys, which
 * audience an access token must carry, which claims hold the data role names
 * and the end user identity, which claims are copied into the context, and
 * the longest token lifetime the issuer may hand out.
 *
 * Only superusers may manage the list.  The list itself is readable by
 * everyone through the pg_trusted_issuers view.
 *
 * src/backend/commands/identity.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include <sys/stat.h>
#include <time.h>
#ifndef WIN32
#include <unistd.h>
#endif

#include "access/genam.h"
#include "access/htup_details.h"
#include "access/parallel.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/indexing.h"
#include "catalog/pg_context.h"
#include "catalog/pg_datarole.h"
#include "catalog/pg_trusted_issuer.h"
#include "commands/identity.h"
#include "common/base64.h"
#include "common/md5.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/parsenodes.h"
#include "storage/fd.h"
#include "tcop/utility.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/json.h"
#include "utils/jsonb.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"

#ifdef USE_OPENSSL
#define OPENSSL_SUPPRESS_DEPRECATED
#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/ecdsa.h>
#include <openssl/evp.h>
#include <openssl/objects.h>
#include <openssl/rsa.h>
#endif

/*
 * The tokens carried by the current connection.  They are backend-private
 * state, deliberately not a GUC: SQL must not be able to establish an
 * identity (E11).
 *
 * identity_access_token is the application credential.  The first one
 * submitted fixes the connection's application (fixed_app_issuer and
 * fixed_app_id); later ones may only renew it.  identity_end_user_token is
 * the sticky end user token of the connection-level message.
 * txn_user_token is the transaction-level end user token, used by the next
 * transaction only.  txn_failure holds the reason a transaction-level token
 * was refused; while it is set, statements are refused too.
 */
static char *identity_access_token = NULL;
static char *identity_end_user_token = NULL;
static char *fixed_app_issuer = NULL;
static char *fixed_app_id = NULL;
static char *txn_user_token = NULL;
static char *txn_failure = NULL;
static bool txn_identity_used = false;

/*
 * Errors of connection-level submissions end the connection; those of
 * transaction-level ones are caught and recorded in txn_failure.
 */
static int	identity_reject_level = FATAL;

static void check_issuer_admin(void);
static void ensure_arg_not_null(FunctionCallInfo fcinfo, int argno,
								const char *argdesc);
static void check_issuer_fields(int32 lifetime, Name user_claim,
								ArrayType *claims);
static Oid trusted_issuer_oid(const char *iss);
static void fill_issuer_values(Oid oid, Datum *values, bool *nulls,
							   NameData *role_claim, NameData *user_claim,
							   FunctionCallInfo fcinfo);


/*
 * Identity tokens and the identity of the current request
 *
 * A token is a JWT: base64url(header).base64url(payload).base64url(signature),
 * signed with RS256 or ES256.  Every token is validated when it is submitted;
 * a failure ends the connection (D3).  The validated identity only records
 * who the request represents: it does not take part in any authorization
 * decision.
 */

#define IDENTITY_REJECT(...) \
	ereport(identity_reject_level, \
			(errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION), \
			 errmsg(__VA_ARGS__)))

/* a key set larger than this is refused before it is parsed */
#define JWKS_MAX_SIZE (1024 * 1024)

/* repeated looks at the same key file are spaced by this many seconds */
#define JWKS_RETRY_SECONDS 1

typedef struct TrustedIssuer
{
	char	   *iss;
	char	   *jwks_uri;
	char	   *aud;
	char	   *role_claim;
	char	   *user_claim;
	char	   *app_claim;
	int32		max_lifetime;
	int32		jwks_ttl;
	bool		enforce_exp;
	bool		enforce_aud;
	List	   *claims;
} TrustedIssuer;

typedef struct ParsedToken
{
	char	   *iss;
	char	   *user;
	char	   *client_id;
	List	   *roles;
	TimestampTz expiry;
	Jsonb	   *payload;
} ParsedToken;

typedef struct IdentityContext
{
	bool		active;
	char	   *app_issuer;
	char	   *client_id;
	char	   *app_id;			/* client_id, or the access token's user */
	char	   *issuer;
	char	   *subject;
	List	   *roles;
	List	   *role_oids;		/* roles as pg_datarole OIDs */
	List	   *claim_keys;
	Jsonb	   *claims;
	Jsonb	   *claims_json;	/* claims_text parsed as jsonb */
	char	   *claims_text;
	char	   *content_id;
	TimestampTz expiry;
} IdentityContext;

/* true while the current transaction has an established context */
static bool context_in_xact = false;

/*
 * The identities available to transactions, built when tokens are submitted:
 *   conn_identity  application credential plus the sticky end user token
 *                  (or either one alone)
 *   app_identity   the application credential alone; conn_identity falls
 *                  back to it when DISCARD ALL drops the sticky token
 *   txn_identity   application credential plus the transaction-level end
 *                  user token
 * current_identity is the one used by the current transaction.
 */
static IdentityContext conn_identity;
static IdentityContext app_identity;
static IdentityContext txn_identity;
static IdentityContext *current_identity = NULL;

#ifdef USE_OPENSSL
typedef struct CachedKey
{
	char	   *kid;
	EVP_PKEY  *pkey;
} CachedKey;

/*
 * The key set of one issuer, as read from its file.  loaded_at is when the
 * file was last read successfully; the set is used until jwks_ttl seconds
 * after it.  attempt_at is when the file was last read, successfully or
 * not, and error explains the last failure.  file_mtime is kept for the
 * log only.
 */
typedef struct IssuerKeys
{
	char	   *iss;
	List	   *keys;			/* CachedKey * */
	pg_time_t	loaded_at;
	pg_time_t	file_mtime;
	pg_time_t	attempt_at;
	char	   *error;
	uint64		generation;		/* changes with every successful read */
} IssuerKeys;

static List *identity_key_cache = NIL;
static uint64 identity_key_generation = 0;

static void clear_cached_keys(IssuerKeys *entry);
static void forget_issuer_keys(const char *iss);
#endif

static MemoryContext identity_memory = NULL;
static MemoryContext txn_identity_memory = NULL;

static MemoryContext
get_identity_memory(void)
{
	if (identity_memory == NULL)
		identity_memory = AllocSetContextCreate(TopMemoryContext,
												"identity context",
												ALLOCSET_SMALL_SIZES);
	return identity_memory;
}

/*
 * b64url_decode -- decode base64url data, tolerating missing padding
 */
static uint8 *
b64url_decode(const char *src, int srclen, int *outlen)
{
	char	   *tmp;
	uint8	   *dst;
	int			i,
				n = 0;
	int			dstlen,
				ret;

	tmp = palloc(srclen + 8);
	for (i = 0; i < srclen; i++)
	{
		char		c = src[i];

		if (c == '=')
			continue;
		if (c == '-')
			c = '+';
		else if (c == '_')
			c = '/';
		tmp[n++] = c;
	}
	while (n % 4 != 0)
		tmp[n++] = '=';

	dstlen = pg_b64_dec_len(n);
	dst = palloc(dstlen > 0 ? dstlen : 1);
	ret = pg_b64_decode(tmp, n, dst, dstlen);
	pfree(tmp);
	if (ret < 0)
		IDENTITY_REJECT("token contains invalid base64url data");
	*outlen = ret;
	return dst;
}

/*
 * JSON helpers.  Token payloads are small, so jsonb is used as the parser.
 */
static JsonbValue *
jsonb_lookup(Jsonb *jb, const char *key)
{
	JsonbValue	k;

	k.type = jbvString;
	k.val.string.val = (char *) key;
	k.val.string.len = strlen(key);
	return findJsonbValueFromContainer(&jb->root, JB_FOBJECT, &k);
}

static Jsonb *
jsonb_from_binary(JsonbValue *v)
{
	int			len = v->val.binary.len;
	Jsonb	   *jb = palloc(VARHDRSZ + len);

	SET_VARSIZE(jb, VARHDRSZ + len);
	memcpy(VARDATA(jb), v->val.binary.data, len);
	return jb;
}

static Jsonb *
jsonb_parse(const char *str)
{
	return DatumGetJsonbP(DirectFunctionCall1(jsonb_in,
											  CStringGetDatum(str)));
}

static bool
jsonb_get_string(Jsonb *jb, const char *key, char **out)
{
	JsonbValue *v = jsonb_lookup(jb, key);

	*out = NULL;
	if (v == NULL || v->type != jbvString)
		return false;
	*out = pnstrdup(v->val.string.val, v->val.string.len);
	return true;
}

static bool
jsonb_get_int64(Jsonb *jb, const char *key, int64 *out)
{
	JsonbValue *v = jsonb_lookup(jb, key);
	char	   *s;

	if (v == NULL || v->type != jbvNumeric)
		return false;
	s = DatumGetCString(DirectFunctionCall1(numeric_out,
											NumericGetDatum(v->val.numeric)));
	*out = pg_strtoint64(s);
	pfree(s);
	return true;
}

static bool
jsonb_get_string_array(Jsonb *jb, const char *key, List **out)
{
	JsonbValue *v = jsonb_lookup(jb, key);
	JsonbIterator *it;
	JsonbValue	val;
	JsonbIteratorToken tok;
	List	   *result = NIL;

	*out = NIL;
	if (v == NULL || v->type != jbvBinary ||
		!JsonContainerIsArray(v->val.binary.data))
		return false;

	it = JsonbIteratorInit(v->val.binary.data);
	while ((tok = JsonbIteratorNext(&it, &val, true)) != WJB_DONE)
	{
		if (tok != WJB_ELEM)
			continue;
		if (val.type != jbvString)
			return false;
		result = lappend(result,
						 pnstrdup(val.val.string.val, val.val.string.len));
	}

	*out = result;
	return true;
}

/*
 * load_trusted_issuer -- read one entry of the trusted issuer list
 */
static bool
load_trusted_issuer(const char *iss, TrustedIssuer *out)
{
	HeapTuple	tup;
	Form_pg_trusted_issuer form;
	Datum		datum;
	bool		isnull;

	memset(out, 0, sizeof(*out));

	tup = SearchSysCache1(TRUSTEDISSUERISS, CStringGetTextDatum(iss));
	if (!HeapTupleIsValid(tup))
		return false;

	form = (Form_pg_trusted_issuer) GETSTRUCT(tup);
	out->role_claim = pstrdup(NameStr(form->role_claim));
	out->user_claim = pstrdup(NameStr(form->user_claim));
	out->max_lifetime = form->maxtokenlifetime;
	out->jwks_ttl = form->jwks_ttl;
	out->enforce_exp = form->enforce_exp;
	out->enforce_aud = form->enforce_aud;

	datum = SysCacheGetAttr(TRUSTEDISSUERISS, tup,
							Anum_pg_trusted_issuer_iss, &isnull);
	if (isnull)
		goto missing;
	out->iss = TextDatumGetCString(datum);

	datum = SysCacheGetAttr(TRUSTEDISSUERISS, tup,
							Anum_pg_trusted_issuer_jwks_uri, &isnull);
	if (isnull)
		goto missing;
	out->jwks_uri = TextDatumGetCString(datum);

	datum = SysCacheGetAttr(TRUSTEDISSUERISS, tup,
							Anum_pg_trusted_issuer_aud, &isnull);
	if (isnull)
		goto missing;
	out->aud = TextDatumGetCString(datum);

	datum = SysCacheGetAttr(TRUSTEDISSUERISS, tup,
							Anum_pg_trusted_issuer_app_claim, &isnull);
	if (!isnull)
		out->app_claim = TextDatumGetCString(datum);

	datum = SysCacheGetAttr(TRUSTEDISSUERISS, tup,
							Anum_pg_trusted_issuer_claims, &isnull);
	if (!isnull)
	{
		ArrayType  *arr = DatumGetArrayTypeP(datum);
		Datum	   *elems;
		bool	   *nulls;
		int			nelems;
		int			i;

		deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
						  &elems, &nulls, &nelems);
		for (i = 0; i < nelems; i++)
		{
			if (nulls[i])
				continue;
			out->claims = lappend(out->claims,
								  TextDatumGetCString(elems[i]));
		}
	}

	ReleaseSysCache(tup);
	return true;

missing:
	ReleaseSysCache(tup);
	return false;
}

/*
 * read_key_source -- read the public key document named by an address
 *
 * Local paths and file:// URLs are supported; http(s) is left to an external
 * refresher for now.  Returns NULL and sets *error on failure.
 */
static char *
read_key_source(const char *uri, pg_time_t *mtime, char **error)
{
	const char *path = uri;
	struct stat st;
	FILE	   *fp;
	StringInfoData buf;

	if (strncmp(uri, "file://", 7) == 0)
		path = uri + 7;

	if (stat(path, &st) != 0)
	{
		*error = psprintf("could not read public key file \"%s\": %m", path);
		return NULL;
	}
	if (st.st_size > JWKS_MAX_SIZE)
	{
		*error = psprintf("public key file \"%s\" is larger than %d bytes",
						  path, JWKS_MAX_SIZE);
		return NULL;
	}
	if ((st.st_mode & S_IWOTH) != 0)
	{
		*error = psprintf("public key file \"%s\" is writable by everyone", path);
		return NULL;
	}
#ifndef WIN32
	if (st.st_uid != geteuid() && st.st_uid != 0)
	{
		*error = psprintf("public key file \"%s\" is not owned by the server's account",
						  path);
		return NULL;
	}
#endif
	*mtime = (pg_time_t) st.st_mtime;

	fp = AllocateFile(path, "rb");
	if (fp == NULL)
	{
		*error = psprintf("could not open public key file \"%s\": %m", path);
		return NULL;
	}

	initStringInfo(&buf);
	for (;;)
	{
		char		chunk[4096];
		size_t		nread;

		nread = fread(chunk, 1, sizeof(chunk), fp);
		if (nread > 0)
			appendBinaryStringInfo(&buf, chunk, nread);
		if (buf.len > JWKS_MAX_SIZE)
		{
			FreeFile(fp);
			*error = psprintf("public key file \"%s\" is larger than %d bytes",
							  path, JWKS_MAX_SIZE);
			return NULL;
		}
		if (nread < sizeof(chunk))
		{
			if (ferror(fp))
			{
				FreeFile(fp);
				*error = psprintf("could not read public key file \"%s\": %m",
								  path);
				return NULL;
			}
			break;
		}
	}
	FreeFile(fp);

	return buf.data;
}

#ifdef USE_OPENSSL

/*
 * jwk_to_pkey -- build a public key from one JWK entry
 */
static EVP_PKEY *
jwk_to_pkey(Jsonb *jwk)
{
	char	   *kty = NULL;

	if (!jsonb_get_string(jwk, "kty", &kty))
		return NULL;

	if (strcmp(kty, "RSA") == 0)
	{
		char	   *ns = NULL,
				   *es = NULL;
		uint8	   *nb,
				   *eb;
		int			nlen,
					elen;
		BIGNUM	   *n,
				   *e;
		RSA		   *rsa;
		EVP_PKEY  *pkey;

		if (!jsonb_get_string(jwk, "n", &ns) ||
			!jsonb_get_string(jwk, "e", &es))
			return NULL;

		nb = b64url_decode(ns, strlen(ns), &nlen);
		eb = b64url_decode(es, strlen(es), &elen);
		n = BN_bin2bn(nb, nlen, NULL);
		e = BN_bin2bn(eb, elen, NULL);
		if (n == NULL || e == NULL)
			return NULL;

		rsa = RSA_new();
		if (rsa == NULL || !RSA_set0_key(rsa, n, e, NULL))
		{
			BN_free(n);
			BN_free(e);
			RSA_free(rsa);
			return NULL;
		}
		pkey = EVP_PKEY_new();
		if (pkey == NULL || !EVP_PKEY_assign_RSA(pkey, rsa))
		{
			RSA_free(rsa);
			EVP_PKEY_free(pkey);
			return NULL;
		}
		return pkey;
	}
	else if (strcmp(kty, "EC") == 0)
	{
		char	   *crv = NULL,
				   *xs = NULL,
				   *ys = NULL;
		uint8	   *xb,
				   *yb;
		int			xlen,
					ylen;
		BIGNUM	   *x,
				   *y;
		EC_KEY	   *ec;
		EC_POINT   *pt;
		const EC_GROUP *group;
		EVP_PKEY  *pkey;

		if (!jsonb_get_string(jwk, "crv", &crv) ||
			strcmp(crv, "P-256") != 0 ||
			!jsonb_get_string(jwk, "x", &xs) ||
			!jsonb_get_string(jwk, "y", &ys))
			return NULL;

		xb = b64url_decode(xs, strlen(xs), &xlen);
		yb = b64url_decode(ys, strlen(ys), &ylen);
		x = BN_bin2bn(xb, xlen, NULL);
		y = BN_bin2bn(yb, ylen, NULL);
		if (x == NULL || y == NULL)
			return NULL;

		ec = EC_KEY_new_by_curve_name(NID_X9_62_prime256v1);
		group = ec ? EC_KEY_get0_group(ec) : NULL;
		pt = group ? EC_POINT_new(group) : NULL;
		if (pt == NULL ||
			!EC_POINT_set_affine_coordinates(group, pt, x, y, NULL) ||
			!EC_KEY_set_public_key(ec, pt))
		{
			BN_free(x);
			BN_free(y);
			EC_POINT_free(pt);
			EC_KEY_free(ec);
			return NULL;
		}
		BN_free(x);
		BN_free(y);
		EC_POINT_free(pt);

		pkey = EVP_PKEY_new();
		if (pkey == NULL || !EVP_PKEY_assign_EC_KEY(pkey, ec))
		{
			EC_KEY_free(ec);
			EVP_PKEY_free(pkey);
			return NULL;
		}
		return pkey;
	}

	return NULL;
}

/*
 * forget_issuer_keys -- drop the cached key set of one issuer
 */
static void
forget_issuer_keys(const char *iss)
{
	ListCell   *lc;
	List	   *keep = NIL;

	foreach(lc, identity_key_cache)
	{
		IssuerKeys *entry = lfirst(lc);

		if (strcmp(entry->iss, iss) == 0)
		{
			clear_cached_keys(entry);
			pfree(entry->iss);
			if (entry->error != NULL)
				pfree(entry->error);
			pfree(entry);
		}
		else
			keep = lappend(keep, entry);
	}
	identity_key_cache = keep;
}

static IssuerKeys *
find_issuer_keys(const char *iss)
{
	ListCell   *lc;

	foreach(lc, identity_key_cache)
	{
		IssuerKeys *entry = lfirst(lc);

		if (strcmp(entry->iss, iss) == 0)
			return entry;
	}
	return NULL;
}

static void
clear_cached_keys(IssuerKeys *entry)
{
	ListCell   *lc;

	foreach(lc, entry->keys)
	{
		CachedKey  *key = lfirst(lc);

		EVP_PKEY_free(key->pkey);
		pfree(key->kid);
		pfree(key);
	}
	entry->keys = NIL;
}

static void
set_cache_error(IssuerKeys *entry, const char *message)
{
	if (entry->error != NULL)
		pfree(entry->error);
	entry->error = MemoryContextStrdup(TopMemoryContext, message);
}

static IssuerKeys *
new_issuer_keys(const char *iss)
{
	MemoryContext oldcxt = MemoryContextSwitchTo(TopMemoryContext);
	IssuerKeys *entry = palloc0(sizeof(IssuerKeys));

	entry->iss = pstrdup(iss);
	identity_key_cache = lappend(identity_key_cache, entry);
	MemoryContextSwitchTo(oldcxt);
	return entry;
}

static void
add_cached_key(IssuerKeys *entry, const char *kid, EVP_PKEY *pkey)
{
	MemoryContext oldcxt = MemoryContextSwitchTo(TopMemoryContext);
	CachedKey  *key = palloc(sizeof(CachedKey));

	key->kid = pstrdup(kid);
	key->pkey = pkey;
	entry->keys = lappend(entry->keys, key);
	MemoryContextSwitchTo(oldcxt);
}

static CachedKey *
lookup_cached_key(IssuerKeys *entry, const char *kid)
{
	ListCell   *lc;

	foreach(lc, entry->keys)
	{
		CachedKey  *key = lfirst(lc);

		if (strcmp(key->kid, kid) == 0)
			return key;
	}
	return NULL;
}

/*
 * refresh_issuer_keys -- read the key file of an issuer into its cache
 *
 * Returns false and leaves the reason in entry->error on failure; the caller
 * then refuses the token, so a failed read never falls back to older keys.
 */
static bool
refresh_issuer_keys(IssuerKeys *entry, const TrustedIssuer *issuer)
{
	char	   *json;
	char	   *error = NULL;
	pg_time_t	mtime = 0;
	Jsonb	   *jwks = NULL;
	JsonbValue *keys;
	JsonbIterator *it;
	JsonbValue	val;
	JsonbIteratorToken tok;
	int			nkeys = 0;

	json = read_key_source(issuer->jwks_uri, &mtime, &error);
	if (json == NULL)
		goto failed;

	PG_TRY();
	{
		jwks = jsonb_parse(json);
	}
	PG_CATCH();
	{
		FlushErrorState();
		jwks = NULL;
	}
	PG_END_TRY();

	if (jwks == NULL)
	{
		error = pstrdup("public key set is not valid JSON");
		goto failed;
	}

	keys = jsonb_lookup(jwks, "keys");
	if (keys == NULL || keys->type != jbvBinary ||
		!JsonContainerIsArray(keys->val.binary.data))
	{
		error = pstrdup("public key set has no keys array");
		goto failed;
	}

	it = JsonbIteratorInit(keys->val.binary.data);
	while ((tok = JsonbIteratorNext(&it, &val, true)) != WJB_DONE)
	{
		Jsonb	   *jwk;
		char	   *kid = NULL;
		EVP_PKEY  *pkey;

		if (tok != WJB_ELEM || val.type != jbvBinary)
			continue;
		jwk = jsonb_from_binary(&val);
		if (!jsonb_get_string(jwk, "kid", &kid))
			continue;
		pkey = jwk_to_pkey(jwk);
		if (pkey == NULL)
			continue;
		add_cached_key(entry, kid, pkey);
		nkeys++;
	}

	entry->file_mtime = mtime;
	entry->loaded_at = entry->attempt_at;
	entry->generation = ++identity_key_generation;
	if (entry->error != NULL)
	{
		pfree(entry->error);
		entry->error = NULL;
	}
	elog(LOG, "loaded %d public key(s) of issuer \"%s\" from \"%s\"",
		 nkeys, issuer->iss, issuer->jwks_uri);
	return true;

failed:
	clear_cached_keys(entry);
	set_cache_error(entry, error);
	elog(LOG, "could not load public keys of issuer \"%s\" from \"%s\": %s",
		 issuer->iss, issuer->jwks_uri, error);
	return false;
}

/*
 * get_issuer_key -- return the key whose kid is named by the token
 *
 * A fresh key set answers without touching the file.  jwks_ttl seconds after
 * the last successful read it is stale and read again, even when the kid is
 * present: a rotated or withdrawn key must not outlive the interval.  A kid
 * miss reads immediately.  Reads are spaced by JWKS_RETRY_SECONDS, which also
 * keeps a failing file from being reopened in a loop; within that interval
 * the answer comes from the set just read.  A failed read never falls back
 * to the keys read before it.
 */
static EVP_PKEY *
get_issuer_key(const TrustedIssuer *issuer, const char *kid)
{
	IssuerKeys *entry;
	CachedKey  *key;
	pg_time_t	now = time(NULL);

	entry = find_issuer_keys(issuer->iss);

	if (entry != NULL && entry->error == NULL &&
		now <= entry->loaded_at + issuer->jwks_ttl)
	{
		key = lookup_cached_key(entry, kid);
		if (key != NULL)
			return key->pkey;
	}

	/* read moments ago: answer from that read rather than reading again */
	if (entry != NULL && now - entry->attempt_at < JWKS_RETRY_SECONDS)
	{
		if (entry->error != NULL)
			IDENTITY_REJECT("public keys of issuer \"%s\" are unavailable: %s",
							issuer->iss, entry->error);
		key = lookup_cached_key(entry, kid);
		if (key != NULL)
			return key->pkey;
		IDENTITY_REJECT("public key \"%s\" of issuer \"%s\" was not found in \"%s\"",
						kid, issuer->iss, issuer->jwks_uri);
	}

	if (entry == NULL)
		entry = new_issuer_keys(issuer->iss);
	else
		clear_cached_keys(entry);

	entry->attempt_at = now;

	if (refresh_issuer_keys(entry, issuer))
	{
		key = lookup_cached_key(entry, kid);
		if (key != NULL)
			return key->pkey;
		IDENTITY_REJECT("public key \"%s\" of issuer \"%s\" was not found in \"%s\"",
						kid, issuer->iss, issuer->jwks_uri);
	}

	IDENTITY_REJECT("public keys of issuer \"%s\" are unavailable: %s",
					issuer->iss, entry->error ? entry->error : "unknown error");
	return NULL;
}

/*
 * verify_token_signature -- check an RS256 or ES256 signature
 */
static void
verify_token_signature(const TrustedIssuer *issuer, const char *alg,
					   const char *kid, const char *input, int input_len,
					   const uint8 *sig, int siglen)
{
	EVP_PKEY  *pkey;
	EVP_MD_CTX *ctx;
	bool		ok = false;

	pkey = get_issuer_key(issuer, kid);

	ctx = EVP_MD_CTX_new();
	if (ctx == NULL ||
		!EVP_DigestVerifyInit(ctx, NULL, EVP_sha256(), NULL, pkey))
		IDENTITY_REJECT("could not initialize signature verification");

	if (strcmp(alg, "RS256") == 0)
	{
		if (EVP_DigestVerifyUpdate(ctx, input, input_len) &&
			EVP_DigestVerifyFinal(ctx, sig, siglen) == 1)
			ok = true;
	}
	else
	{
		BIGNUM	   *r,
				   *s;
		ECDSA_SIG  *esig;
		unsigned char *der = NULL;
		int			derlen;

		if (siglen != 64)
			IDENTITY_REJECT("invalid ES256 signature length");

		r = BN_bin2bn(sig, 32, NULL);
		s = BN_bin2bn(sig + 32, 32, NULL);
		esig = ECDSA_SIG_new();
		if (r == NULL || s == NULL || esig == NULL ||
			!ECDSA_SIG_set0(esig, r, s))
			IDENTITY_REJECT("invalid ES256 signature");

		derlen = i2d_ECDSA_SIG(esig, &der);
		if (derlen > 0 &&
			EVP_DigestVerifyUpdate(ctx, input, input_len) &&
			EVP_DigestVerifyFinal(ctx, der, derlen) == 1)
			ok = true;

		OPENSSL_free(der);
		ECDSA_SIG_free(esig);
	}

	EVP_MD_CTX_free(ctx);

	if (!ok)
		IDENTITY_REJECT("token signature does not verify");
}

#else							/* !USE_OPENSSL */

static void
forget_issuer_keys(const char *iss)
{
}

static void *
get_issuer_key(const TrustedIssuer *issuer, const char *kid)
{
	IDENTITY_REJECT("identity tokens require a build with OpenSSL");
	return NULL;
}

static void
verify_token_signature(const TrustedIssuer *issuer, const char *alg,
					   const char *kid, const char *input, int input_len,
					   const uint8 *sig, int siglen)
{
	IDENTITY_REJECT("identity tokens require a build with OpenSSL");
}

#endif							/* USE_OPENSSL */

/*
 * issuer_key_generation -- the generation of an issuer's cached key set
 *
 * 0 when the set is not cached or its last read failed.
 */
static uint64
issuer_key_generation(const char *iss)
{
#ifdef USE_OPENSSL
	IssuerKeys *entry = find_issuer_keys(iss);

	if (entry != NULL && entry->error == NULL)
		return entry->generation;
#endif
	return 0;
}

/*
 * The verified token cache.  A token whose signature was verified against a
 * key set keeps that result while the same key set is in use, so that a
 * token submitted again (typically a transaction-level end user token) is
 * not verified again.  Everything else (issuer, expiry, audience, roles) is
 * checked on every use.
 */
typedef struct VerifiedToken
{
	char	   *token;
	char	   *iss;
	char	   *kid;
	Jsonb	   *payload;
	uint64		generation;
} VerifiedToken;

#define VERIFIED_TOKEN_CACHE_SIZE 64

static List *verified_tokens = NIL;	/* most recently used first */

static void
free_verified_token(VerifiedToken *vt)
{
	pfree(vt->token);
	pfree(vt->iss);
	pfree(vt->kid);
	pfree(vt->payload);
	pfree(vt);
}

static VerifiedToken *
find_verified_token(const char *token)
{
	ListCell   *lc;

	foreach(lc, verified_tokens)
	{
		VerifiedToken *vt = lfirst(lc);

		if (strcmp(vt->token, token) == 0)
		{
			MemoryContext oldcxt = MemoryContextSwitchTo(TopMemoryContext);

			verified_tokens = foreach_delete_current(verified_tokens, lc);
			verified_tokens = lcons(vt, verified_tokens);
			MemoryContextSwitchTo(oldcxt);
			return vt;
		}
	}
	return NULL;
}

static void
forget_verified_token(VerifiedToken *vt)
{
	verified_tokens = list_delete_ptr(verified_tokens, vt);
	free_verified_token(vt);
}

static void
remember_verified_token(const char *token, const char *iss, const char *kid,
						Jsonb *payload, uint64 generation)
{
	MemoryContext oldcxt;
	VerifiedToken *vt;

	if (generation == 0)
		return;

	oldcxt = MemoryContextSwitchTo(TopMemoryContext);
	vt = palloc(sizeof(VerifiedToken));
	vt->token = pstrdup(token);
	vt->iss = pstrdup(iss);
	vt->kid = pstrdup(kid);
	vt->payload = palloc(VARSIZE_ANY(payload));
	memcpy(vt->payload, payload, VARSIZE_ANY(payload));
	vt->generation = generation;
	verified_tokens = lcons(vt, verified_tokens);

	if (list_length(verified_tokens) > VERIFIED_TOKEN_CACHE_SIZE)
	{
		VerifiedToken *last = llast(verified_tokens);

		verified_tokens = list_delete_last(verified_tokens);
		free_verified_token(last);
	}
	MemoryContextSwitchTo(oldcxt);
}

/*
 * token_aud_matches -- does the payload carry the expected audience?
 */
static bool
token_aud_matches(Jsonb *payload, const char *expected)
{
	JsonbValue *v = jsonb_lookup(payload, "aud");
	size_t		elen = strlen(expected);

	if (v == NULL)
		return false;

	if (v->type == jbvString)
		return v->val.string.len == elen &&
			strncmp(v->val.string.val, expected, elen) == 0;

	if (v->type == jbvBinary && JsonContainerIsArray(v->val.binary.data))
	{
		JsonbIterator *it = JsonbIteratorInit(v->val.binary.data);
		JsonbValue	val;
		JsonbIteratorToken tok;

		while ((tok = JsonbIteratorNext(&it, &val, true)) != WJB_DONE)
		{
			if (tok == WJB_ELEM && val.type == jbvString &&
				val.val.string.len == elen &&
				strncmp(val.val.string.val, expected, elen) == 0)
				return true;
		}
	}

	return false;
}

/*
 * parse_and_validate_token -- validate one token and extract what it says
 */
static void
parse_and_validate_token(const char *token, bool is_access,
						 ParsedToken *out)
{
	const char *dot1;
	const char *dot2;
	int			hlen;
	int			plen;
	int			slen;
	int			declen;
	uint8	   *decoded;
	char	   *hjson;
	char	   *pjson;
	uint8	   *sig;
	int			siglen;
	char	   *signed_input;
	Jsonb	   *header;
	Jsonb	   *payload;
	char	   *alg = NULL;
	char	   *kid = NULL;
	char	   *iss = NULL;
	TrustedIssuer issuer;
	int64		exp;
	int64		iat;
	int64		nbf;
	ListCell   *lc;

	VerifiedToken *vt;

	memset(out, 0, sizeof(*out));

	/*
	 * A token verified before against the same key set skips the signature
	 * check; the key must still be current (a stale set is read again
	 * here).
	 */
	vt = find_verified_token(token);
	if (vt != NULL)
	{
		iss = pstrdup(vt->iss);
		kid = pstrdup(vt->kid);
		payload = palloc(VARSIZE_ANY(vt->payload));
		memcpy(payload, vt->payload, VARSIZE_ANY(vt->payload));

		if (!load_trusted_issuer(iss, &issuer))
			IDENTITY_REJECT("issuer \"%s\" is not trusted", iss);
		(void) get_issuer_key(&issuer, kid);
		if (issuer_key_generation(iss) != vt->generation)
		{
			forget_verified_token(vt);
			vt = NULL;
		}
	}

	if (vt == NULL)
	{
	dot1 = strchr(token, '.');
	dot2 = dot1 ? strchr(dot1 + 1, '.') : NULL;
	if (dot1 == NULL || dot2 == NULL)
		IDENTITY_REJECT("malformed identity token");

	hlen = dot1 - token;
	plen = dot2 - dot1 - 1;
	slen = strlen(dot2 + 1);

	decoded = b64url_decode(token, hlen, &declen);
	hjson = pnstrdup((char *) decoded, declen);
	header = jsonb_parse(hjson);

	decoded = b64url_decode(dot1 + 1, plen, &declen);
	pjson = pnstrdup((char *) decoded, declen);
	payload = jsonb_parse(pjson);

	sig = b64url_decode(dot2 + 1, slen, &siglen);

	signed_input = pnstrdup(token, hlen + 1 + plen);

	if (!jsonb_get_string(header, "alg", &alg))
		IDENTITY_REJECT("token header has no alg");
	if (!jsonb_get_string(header, "kid", &kid))
		IDENTITY_REJECT("token header has no kid");
	if (strcmp(alg, "RS256") != 0 && strcmp(alg, "ES256") != 0)
		IDENTITY_REJECT("unsupported token signature algorithm \"%s\"", alg);

	if (!jsonb_get_string(payload, "iss", &iss))
		IDENTITY_REJECT("token has no iss");

	if (!load_trusted_issuer(iss, &issuer))
		IDENTITY_REJECT("issuer \"%s\" is not trusted", iss);

	verify_token_signature(&issuer, alg, kid, signed_input,
						   (int) strlen(signed_input), sig, siglen);

	remember_verified_token(token, iss, kid, payload,
							issuer_key_generation(iss));
	}

	/*
	 * exp is required unless the issuer is in transition.  A token without
	 * exp never expires: its context is still bounded by the transaction.
	 */
	if (!jsonb_get_int64(payload, "exp", &exp))
	{
		if (issuer.enforce_exp)
			IDENTITY_REJECT("token has no exp");
		ereport(WARNING,
				(errmsg("token from issuer \"%s\" has no exp; accepted because enforce_exp is off",
						iss)));
		exp = 0;
	}
	if (jsonb_get_int64(payload, "nbf", &nbf) &&
		(int64) timestamptz_to_time_t(GetCurrentTimestamp()) < nbf - 60)
		IDENTITY_REJECT("token is not valid yet");
	if (!jsonb_get_int64(payload, "iat", &iat))
		IDENTITY_REJECT("token has no iat");
	if (exp != 0)
	{
		if (exp <= (int64) timestamptz_to_time_t(GetCurrentTimestamp()))
			IDENTITY_REJECT("token has expired");
		if (exp - iat > issuer.max_lifetime)
			IDENTITY_REJECT("token lifetime exceeds the limit of issuer \"%s\"",
							iss);
	}

	if (is_access)
	{
		if (jsonb_lookup(payload, "aud") == NULL)
		{
			if (issuer.enforce_aud)
				IDENTITY_REJECT("access token has no aud");
			ereport(WARNING,
					(errmsg("access token from issuer \"%s\" has no aud; accepted because enforce_aud is off",
							iss)));
		}
		else if (!token_aud_matches(payload, issuer.aud))
			IDENTITY_REJECT("access token audience does not match issuer \"%s\"",
							iss);
	}

	if (!jsonb_get_string(payload, issuer.user_claim, &out->user))
		IDENTITY_REJECT("token has no \"%s\" claim", issuer.user_claim);

	if (!jsonb_get_string_array(payload, issuer.role_claim, &out->roles) ||
		out->roles == NIL)
		IDENTITY_REJECT("token role claim \"%s\" is missing or not a non-empty string array",
						issuer.role_claim);

	foreach(lc, out->roles)
	{
		char	   *role = lfirst(lc);

		if (!OidIsValid(GetSysCacheOid1(DATAROLENAME, Anum_pg_datarole_oid,
										CStringGetDatum(role))))
			IDENTITY_REJECT("token names data role \"%s\" which does not exist",
							role);
	}

	(void) jsonb_get_string(payload, "client_id", &out->client_id);

	out->iss = iss;
	out->expiry = exp == 0 ? (TimestampTz) INT64CONST(0x7FFFFFFFFFFFFFFF)
		: time_t_to_timestamptz((pg_time_t) exp);
	out->payload = payload;
}

static void
add_roles(List **target, List *roles)
{
	ListCell   *lc;

	foreach(lc, roles)
	{
		char	   *role = lfirst(lc);
		ListCell   *lc2;
		bool		seen = false;

		foreach(lc2, *target)
		{
			if (strcmp((char *) lfirst(lc2), role) == 0)
			{
				seen = true;
				break;
			}
		}
		if (!seen)
			*target = lappend(*target, pstrdup(role));
	}
}

static Jsonb *
jsonb_copy(Jsonb *jb)
{
	int			len = VARSIZE_ANY(jb);
	Jsonb	   *copy = palloc(len);

	memcpy(copy, jb, len);
	return copy;
}


static int
str_ptr_cmp(const void *a, const void *b)
{
	const char *sa = *(const char * const *) a;
	const char *sb = *(const char * const *) b;

	return strcmp(sa, sb);
}

/* sorted copy of a List of char *, as an array */
static char **
sorted_list_array(List *list, int *count)
{
	int			n = list_length(list);
	char	  **arr = palloc(sizeof(char *) * (n > 0 ? n : 1));
	ListCell   *lc;
	int			i = 0;

	foreach(lc, list)
		arr[i++] = (char *) lfirst(lc);
	if (n > 1)
		qsort(arr, n, sizeof(char *), str_ptr_cmp);
	*count = n;
	return arr;
}

static void
append_json_value(StringInfo buf, JsonbValue *v)
{
	if (v == NULL)
	{
		appendStringInfoString(buf, "null");
		return;
	}

	switch (v->type)
	{
		case jbvNull:
			appendStringInfoString(buf, "null");
			break;
		case jbvBool:
			appendStringInfoString(buf, v->val.boolean ? "true" : "false");
			break;
		case jbvNumeric:
			{
				char	   *s = DatumGetCString(DirectFunctionCall1(numeric_out,
																	   NumericGetDatum(v->val.numeric)));

				appendStringInfoString(buf, s);
				pfree(s);
			}
			break;
		case jbvString:
			{
				char	   *s = pnstrdup(v->val.string.val, v->val.string.len);

				escape_json(buf, s);
			}
			break;
		case jbvBinary:
			{
				Jsonb	   *sub = JsonbValueToJsonb(v);

				JsonbToCString(buf, &sub->root, VARSIZE(sub));
			}
			break;
	}
}

/* the claims named by the issuer's include list, as JSON text */
static char *
build_claims_text(Jsonb *payload, List *keys)
{
	StringInfoData buf;
	char	  **sorted;
	int			n;
	int			i;
	bool		first = true;

	initStringInfo(&buf);
	appendStringInfoChar(&buf, '{');
	sorted = sorted_list_array(keys, &n);
	for (i = 0; i < n; i++)
	{
		JsonbValue *v;

		/*
		 * exp, iat and jti differ between tokens that describe the same
		 * identity; they never enter the context, even when listed.
		 */
		if (strcmp(sorted[i], "exp") == 0 ||
			strcmp(sorted[i], "iat") == 0 ||
			strcmp(sorted[i], "jti") == 0)
			continue;

		v = jsonb_lookup(payload, sorted[i]);
		if (v == NULL)
			continue;
		if (!first)
			appendStringInfoChar(&buf, ',');
		first = false;
		escape_json(&buf, sorted[i]);
		appendStringInfoChar(&buf, ':');
		append_json_value(&buf, v);
	}
	appendStringInfoChar(&buf, '}');

	return buf.data;
}

/* the normalized content whose hash is the content ID */
static char *
build_canonical(IdentityContext *ctx)
{
	StringInfoData buf;
	char	  **roles;
	int			n;
	int			i;

	initStringInfo(&buf);

	appendStringInfoString(&buf, "{\"application\":{\"iss\":");
	if (ctx->app_issuer)
		escape_json(&buf, ctx->app_issuer);
	else
		appendStringInfoString(&buf, "null");
	appendStringInfoString(&buf, ",\"client_id\":");
	if (ctx->client_id)
		escape_json(&buf, ctx->client_id);
	else
		appendStringInfoString(&buf, "null");

	appendStringInfoString(&buf, "},\"subject\":{\"iss\":");
	escape_json(&buf, ctx->issuer);
	appendStringInfoString(&buf, ",\"sub\":");
	escape_json(&buf, ctx->subject);

	appendStringInfoString(&buf, "},\"roles\":[");
	roles = sorted_list_array(ctx->roles, &n);
	for (i = 0; i < n; i++)
	{
		if (i > 0)
			appendStringInfoChar(&buf, ',');
		escape_json(&buf, roles[i]);
	}
	appendStringInfoString(&buf, "],\"claims\":");
	appendStringInfoString(&buf, ctx->claims_text);
	appendStringInfoChar(&buf, '}');

	return buf.data;
}

static char *
content_id_of(const char *canonical)
{
	char		hex[MD5_PASSWD_LEN + 1];
	const char *errstr = NULL;

	if (!pg_md5_hash(canonical, strlen(canonical), hex, &errstr))
		elog(ERROR, "could not compute content ID: %s",
			 errstr ? errstr : "unknown error");
	return pstrdup(hex);
}

/* is a content ID already recorded in pg_context? */
static bool
context_content_exists(const char *content_id)
{
	Relation	rel;
	ScanKeyData key;
	SysScanDesc scan;
	bool		found;

	rel = table_open(ContextRelationId, AccessShareLock);
	ScanKeyInit(&key, Anum_pg_context_ctxid, BTEqualStrategyNumber,
				F_TEXTEQ, CStringGetTextDatum(content_id));
	scan = systable_beginscan(rel, ContextIdIndexId, true, NULL, 1, &key);
	found = HeapTupleIsValid(systable_getnext(scan));
	systable_endscan(scan);
	table_close(rel, AccessShareLock);
	return found;
}

/*
 * append the context content to pg_context; there is no update path.  A
 * content that is already recorded is not written again, so that a
 * transaction-level token submitted for every transaction does not add a row
 * each time.
 */
static void
record_context_content(IdentityContext *ctx)
{
	Relation	rel;
	Oid			oid;
	Datum		values[Natts_pg_context];
	bool		nulls[Natts_pg_context];
	ArrayType  *rolesarr;
	Datum	   *roledatums;
	int			nroles = list_length(ctx->roles);
	int			i = 0;
	ListCell   *lc;
	HeapTuple	tup;

	if (context_content_exists(ctx->content_id))
		return;

	roledatums = palloc(sizeof(Datum) * (nroles > 0 ? nroles : 1));
	foreach(lc, ctx->roles)
		roledatums[i++] = CStringGetTextDatum((char *) lfirst(lc));
	rolesarr = construct_array(roledatums, nroles, TEXTOID, -1, false,
							   TYPALIGN_INT);

	rel = table_open(ContextRelationId, RowExclusiveLock);
	oid = GetNewOidWithIndex(rel, ContextOidIndexId, Anum_pg_context_oid);

	memset(nulls, false, sizeof(nulls));
	values[Anum_pg_context_oid - 1] = ObjectIdGetDatum(oid);
	values[Anum_pg_context_ctxid - 1] = CStringGetTextDatum(ctx->content_id);
	values[Anum_pg_context_ctxissuer - 1] = CStringGetTextDatum(ctx->issuer);
	values[Anum_pg_context_ctxsubject - 1] = CStringGetTextDatum(ctx->subject);
	values[Anum_pg_context_ctxroles - 1] = PointerGetDatum(rolesarr);
	values[Anum_pg_context_ctxclaims - 1] = CStringGetTextDatum(ctx->claims_text);

	tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
	CatalogTupleInsert(rel, tup);
	heap_freetuple(tup);
	table_close(rel, RowExclusiveLock);
}

/*
 * build_identity_context -- validate tokens and describe the identity they
 * carry
 *
 * The result is written to *out and allocated in cxt.  Errors are raised at
 * identity_reject_level.  Must run inside a transaction.
 */
static void
build_identity_context(const char *access_token, const char *end_user_token,
					   IdentityContext *out, MemoryContext cxt)
{
	ParsedToken access;
	ParsedToken user;
	bool		have_access = (access_token != NULL && access_token[0] != '\0');
	bool		have_user = (end_user_token != NULL && end_user_token[0] != '\0');
	ParsedToken *effective;
	TrustedIssuer effective_issuer;
	MemoryContext oldcxt;
	ListCell   *lc;
	TimestampTz expiry;

	if (have_access)
		parse_and_validate_token(access_token, true, &access);
	if (have_user)
		parse_and_validate_token(end_user_token, false, &user);

	effective = have_user ? &user : &access;
	if (!load_trusted_issuer(effective->iss, &effective_issuer))
		IDENTITY_REJECT("issuer \"%s\" is not trusted", effective->iss);

	/*
	 * The two tokens must belong to the same application: when the issuer
	 * configures an application claim, the end user token has to name the
	 * access token's client.
	 */
	if (have_access && have_user && effective_issuer.app_claim != NULL)
	{
		char	   *app = NULL;

		if (!jsonb_get_string(user.payload, effective_issuer.app_claim,
							  &app) ||
			access.client_id == NULL ||
			strcmp(app, access.client_id) != 0)
			IDENTITY_REJECT("end user token application claim \"%s\" does not match the access token",
							effective_issuer.app_claim);
	}

	expiry = effective->expiry;
	if (have_access && have_user)
		expiry = Min(access.expiry, user.expiry);

	oldcxt = MemoryContextSwitchTo(cxt);

	memset(out, 0, sizeof(*out));

	out->issuer = pstrdup(effective->iss);
	out->subject = pstrdup(effective->user);
	out->expiry = expiry;
	out->active = true;

	if (have_access)
	{
		out->app_issuer = pstrdup(access.iss);
		out->client_id = access.client_id ? pstrdup(access.client_id) : NULL;
		out->app_id = pstrdup(access.client_id ? access.client_id : access.user);
	}

	if (have_access)
		add_roles(&out->roles, access.roles);
	if (have_user)
		add_roles(&out->roles, user.roles);

	foreach(lc, out->roles)
	{
		Oid			roleoid;

		roleoid = GetSysCacheOid1(DATAROLENAME, Anum_pg_datarole_oid,
								  CStringGetDatum((char *) lfirst(lc)));
		if (OidIsValid(roleoid))
			out->role_oids = lappend_oid(out->role_oids, roleoid);
	}

	foreach(lc, effective_issuer.claims)
		out->claim_keys = lappend(out->claim_keys, pstrdup(lfirst(lc)));

	out->claims = jsonb_copy(effective->payload);
	out->claims_text = build_claims_text(effective->payload,
										 effective_issuer.claims);
	out->claims_json = jsonb_parse(out->claims_text);
	out->content_id = content_id_of(build_canonical(out));

	MemoryContextSwitchTo(oldcxt);

	/* the temporary transaction has no active snapshot yet */
	PushActiveSnapshot(GetTransactionSnapshot());
	record_context_content(out);
	PopActiveSnapshot();
}

static MemoryContext
new_identity_memory(const char *name)
{
	return AllocSetContextCreate(TopMemoryContext, name,
								 ALLOCSET_SMALL_SIZES);
}

/* forget the transaction-level token and the identity built from it */
static void
clear_txn_identity(void)
{
	if (txn_identity_memory != NULL)
		MemoryContextDelete(txn_identity_memory);
	txn_identity_memory = NULL;
	memset(&txn_identity, 0, sizeof(txn_identity));
	txn_user_token = NULL;
	txn_identity_used = false;
	if (current_identity == &txn_identity)
		current_identity = NULL;
}

static void
clear_txn_failure(void)
{
	if (txn_failure != NULL)
		pfree(txn_failure);
	txn_failure = NULL;
}

static void
set_txn_failure(const char *reason)
{
	clear_txn_failure();
	txn_failure = MemoryContextStrdup(TopMemoryContext, reason);
	ereport(LOG,
			(errmsg("transaction identity token rejected: %s", reason)));
}

/*
 * set_identity_tokens -- the connection-level submission
 *
 * The access token is the application credential.  When absent, the one
 * already on the connection stays; when present, the first one fixes the
 * connection's application and later ones may only renew it.  The end user
 * token replaces the sticky one (absent clears it).  A failure is reported
 * as FATAL: the connection is ended rather than continuing without the
 * identity it asked for.
 */
void
set_identity_tokens(const char *access_token, const char *end_user_token)
{
	bool		have_access = (access_token != NULL && access_token[0] != '\0');
	bool		have_user = (end_user_token != NULL && end_user_token[0] != '\0');
	char	   *new_access;
	char	   *new_user;
	MemoryContext newcxt;
	MemoryContext newtxncxt = NULL;
	IdentityContext new_conn;
	IdentityContext new_app;
	IdentityContext new_txn;

	identity_reject_level = FATAL;

	newcxt = new_identity_memory("identity tokens");
	new_access = have_access ? MemoryContextStrdup(newcxt, access_token) :
		identity_access_token ? MemoryContextStrdup(newcxt, identity_access_token) :
		NULL;
	new_user = have_user ? MemoryContextStrdup(newcxt, end_user_token) : NULL;

	memset(&new_conn, 0, sizeof(new_conn));
	memset(&new_app, 0, sizeof(new_app));
	memset(&new_txn, 0, sizeof(new_txn));

	if (new_access != NULL || new_user != NULL)
	{
		/*
		 * Everything below may read the catalogs, so it runs in a
		 * transaction of its own; the message is only accepted outside a
		 * transaction block.
		 */
		StartTransactionCommand();

		/* a superuser session is the maintenance path; it carries no context */
		if (superuser())
			IDENTITY_REJECT("identity tokens cannot be used by a superuser");

		build_identity_context(new_access, new_user, &new_conn, newcxt);

		if (new_access != NULL)
		{
			if (new_user != NULL)
				build_identity_context(new_access, NULL, &new_app, newcxt);
			else
				new_app = new_conn;

			if (fixed_app_issuer != NULL &&
				(strcmp(fixed_app_issuer, new_app.app_issuer) != 0 ||
				 strcmp(fixed_app_id, new_app.app_id) != 0))
				IDENTITY_REJECT("access token of application \"%s\" from issuer \"%s\" cannot replace the credential of application \"%s\" from issuer \"%s\" on this connection",
								new_app.app_id, new_app.app_issuer,
								fixed_app_id, fixed_app_issuer);
		}

		/* a pending transaction-level token follows the new credential */
		if (txn_user_token != NULL)
		{
			newtxncxt = new_identity_memory("transaction identity");
			build_identity_context(new_access, txn_user_token, &new_txn,
								   newtxncxt);
		}

		CommitTransactionCommand();
	}

	if (new_access != NULL && fixed_app_issuer == NULL)
	{
		fixed_app_issuer = MemoryContextStrdup(TopMemoryContext,
											   new_app.app_issuer);
		fixed_app_id = MemoryContextStrdup(TopMemoryContext, new_app.app_id);
	}

	if (newtxncxt != NULL)
	{
		char	   *token = MemoryContextStrdup(newtxncxt, txn_user_token);

		MemoryContextDelete(txn_identity_memory);
		txn_identity_memory = newtxncxt;
		txn_identity = new_txn;
		txn_user_token = token;
	}

	if (identity_memory != NULL)
		MemoryContextDelete(identity_memory);
	identity_memory = newcxt;
	identity_access_token = new_access;
	identity_end_user_token = new_user;
	conn_identity = new_conn;
	app_identity = new_app;
}

/*
 * set_transaction_identity_token -- the transaction-level submission
 *
 * The token is checked at once.  Success produces no reply: the token is
 * kept for the next transaction.  A failure is recorded and reported on the
 * next statement; until the frontend submits another token (or an empty
 * one) or runs DISCARD ALL, statements are refused, so the work meant for
 * that user never runs under the application's identity alone.
 */
void
set_transaction_identity_token(const char *end_user_token)
{
	bool		have_user = (end_user_token != NULL && end_user_token[0] != '\0');
	MemoryContext callercxt = CurrentMemoryContext;
	MemoryContext newcxt;
	IdentityContext new_txn;
	ErrorData  *edata = NULL;

	clear_txn_identity();
	clear_txn_failure();

	if (!have_user)
		return;

	if (IsTransactionOrTransactionBlock())
	{
		set_txn_failure("identity tokens cannot be submitted inside a transaction block");
		return;
	}

	newcxt = new_identity_memory("transaction identity");
	memset(&new_txn, 0, sizeof(new_txn));

	identity_reject_level = ERROR;
	PG_TRY();
	{
		StartTransactionCommand();

		/* not caught: FATAL does not return through PG_CATCH */
		if (superuser())
			ereport(FATAL,
					(errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION),
					 errmsg("identity tokens cannot be used by a superuser")));

		build_identity_context(identity_access_token, end_user_token,
							   &new_txn, newcxt);
		CommitTransactionCommand();
	}
	PG_CATCH();
	{
		MemoryContextSwitchTo(callercxt);
		edata = CopyErrorData();
		FlushErrorState();
		AbortCurrentTransaction();
	}
	PG_END_TRY();
	identity_reject_level = FATAL;

	if (edata != NULL)
	{
		MemoryContextDelete(newcxt);
		set_txn_failure(edata->message);
		FreeErrorData(edata);
		return;
	}

	txn_identity_memory = newcxt;
	txn_identity = new_txn;
	txn_user_token = MemoryContextStrdup(newcxt, end_user_token);
}

/*
 * identity_discard_all -- DISCARD ALL drops the end user tokens
 *
 * The application credential stays: the connection still belongs to its
 * application.  The rest of the DISCARD ALL statement runs without a
 * context, so that it can reset the session parameters that a context
 * freezes.
 */
void
identity_discard_all(void)
{
	clear_txn_identity();
	clear_txn_failure();
	identity_end_user_token = NULL;
	conn_identity = app_identity;
	context_in_xact = false;
	current_identity = NULL;
}

/* the identity the next (or current) transaction uses */
static IdentityContext *
select_identity(void)
{
	if (txn_identity.active)
		return &txn_identity;
	if (conn_identity.active)
		return &conn_identity;
	return NULL;
}


/*
 * check_issuer_admin -- the list may only be changed by a superuser
 */
static void
check_issuer_admin(void)
{
	if (!superuser())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to manage trusted issuers")));
}

static void
ensure_arg_not_null(FunctionCallInfo fcinfo, int argno, const char *argdesc)
{
	if (PG_ARGISNULL(argno))
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("%s must not be null", argdesc)));
}

/*
 * check_issuer_fields -- validate values shared by registration and update
 *
 * The user identity claim has to be part of the claim list: the context
 * copies the claims in that list, and a user identity that is not copied
 * would leave the context without a subject.
 */
static void
check_issuer_fields(int32 lifetime, Name user_claim, ArrayType *claims)
{
	Datum	   *elems;
	bool	   *nulls;
	int			nelems;
	bool		found = false;
	int			i;

	if (lifetime <= 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("max_token_lifetime must be greater than zero")));

	deconstruct_array(claims, TEXTOID, -1, false, TYPALIGN_INT,
					  &elems, &nulls, &nelems);
	for (i = 0; i < nelems; i++)
	{
		char	   *key;

		if (nulls[i])
			continue;
		key = TextDatumGetCString(elems[i]);
		if (strcmp(key, NameStr(*user_claim)) == 0)
			found = true;
		pfree(key);
	}

	if (!found)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("user identifier claim \"%s\" must be included in the claim list",
						NameStr(*user_claim))));
}

static Oid
trusted_issuer_oid(const char *iss)
{
	return GetSysCacheOid1(TRUSTEDISSUERISS, Anum_pg_trusted_issuer_oid,
						   CStringGetTextDatum(iss));
}

static void
fill_issuer_values(Oid oid, Datum *values, bool *nulls,
				   NameData *role_claim, NameData *user_claim,
				   FunctionCallInfo fcinfo)
{
	MemSet(nulls, false, sizeof(bool) * Natts_pg_trusted_issuer);

	values[Anum_pg_trusted_issuer_oid - 1] = ObjectIdGetDatum(oid);
	values[Anum_pg_trusted_issuer_iss - 1] = PG_GETARG_DATUM(0);
	values[Anum_pg_trusted_issuer_jwks_uri - 1] = PG_GETARG_DATUM(1);
	values[Anum_pg_trusted_issuer_aud - 1] = PG_GETARG_DATUM(2);

	namestrcpy(role_claim, NameStr(*PG_GETARG_NAME(3)));
	values[Anum_pg_trusted_issuer_role_claim - 1] = NameGetDatum(role_claim);

	namestrcpy(user_claim, NameStr(*PG_GETARG_NAME(4)));
	values[Anum_pg_trusted_issuer_user_claim - 1] = NameGetDatum(user_claim);

	values[Anum_pg_trusted_issuer_maxtokenlifetime - 1] =
		Int32GetDatum(PG_GETARG_INT32(5));
	values[Anum_pg_trusted_issuer_claims - 1] = PG_GETARG_DATUM(6);
	values[Anum_pg_trusted_issuer_jwks_ttl - 1] = Int32GetDatum(PG_GETARG_INT32(8));
	values[Anum_pg_trusted_issuer_enforce_exp - 1] = BoolGetDatum(PG_GETARG_BOOL(9));
	values[Anum_pg_trusted_issuer_enforce_aud - 1] = BoolGetDatum(PG_GETARG_BOOL(10));

	if (PG_ARGISNULL(7))
		nulls[Anum_pg_trusted_issuer_app_claim - 1] = true;
	else
		values[Anum_pg_trusted_issuer_app_claim - 1] = PG_GETARG_DATUM(7);
}

/*
 * check_jwks_uri -- the key set must come from a local file
 *
 * Fetching over http(s) is left to an external refresher for now; the
 * address form is the only thing this check rules out.
 */
static void
check_jwks_uri(const char *uri)
{
	if (strncmp(uri, "http://", 7) == 0 ||
		strncmp(uri, "https://", 8) == 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("public keys must be read from a local file, not \"%s\"", uri),
				 errhint("Have an external refresher write the key set to a local file.")));
}

/*
 * pg_create_trusted_issuer -- add an issuer to the trusted list
 */
Datum
pg_create_trusted_issuer(PG_FUNCTION_ARGS)
{
	Datum		values[Natts_pg_trusted_issuer];
	bool		nulls[Natts_pg_trusted_issuer];
	NameData	role_claim;
	NameData	user_claim;
	Relation	rel;
	Oid			oid;
	HeapTuple	tup;
	char	   *iss;

	check_issuer_admin();
	ensure_arg_not_null(fcinfo, 0, "iss");
	ensure_arg_not_null(fcinfo, 1, "jwks_uri");
	ensure_arg_not_null(fcinfo, 2, "aud");
	ensure_arg_not_null(fcinfo, 3, "role_claim");
	ensure_arg_not_null(fcinfo, 4, "user_claim");
	ensure_arg_not_null(fcinfo, 5, "max_token_lifetime");
	ensure_arg_not_null(fcinfo, 6, "claim list");
	ensure_arg_not_null(fcinfo, 8, "jwks_ttl");
	ensure_arg_not_null(fcinfo, 9, "enforce_exp");
	ensure_arg_not_null(fcinfo, 10, "enforce_aud");

	check_jwks_uri(text_to_cstring(PG_GETARG_TEXT_PP(1)));
	check_issuer_fields(PG_GETARG_INT32(5), PG_GETARG_NAME(4),
						PG_GETARG_ARRAYTYPE_P(6));
	if (PG_GETARG_INT32(8) < 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("jwks_ttl must not be negative")));

	iss = text_to_cstring(PG_GETARG_TEXT_PP(0));
	if (OidIsValid(trusted_issuer_oid(iss)))
		ereport(ERROR,
				(errcode(ERRCODE_DUPLICATE_OBJECT),
				 errmsg("trusted issuer \"%s\" already exists", iss)));

	rel = table_open(TrustedIssuerRelationId, RowExclusiveLock);
	oid = GetNewOidWithIndex(rel, TrustedIssuerOidIndexId,
							 Anum_pg_trusted_issuer_oid);
	fill_issuer_values(oid, values, nulls, &role_claim, &user_claim,
					   fcinfo);
	tup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
	CatalogTupleInsert(rel, tup);
	heap_freetuple(tup);
	table_close(rel, RowExclusiveLock);

	PG_RETURN_VOID();
}

/*
 * pg_alter_trusted_issuer -- replace every field of an existing issuer
 */
Datum
pg_alter_trusted_issuer(PG_FUNCTION_ARGS)
{
	Datum		values[Natts_pg_trusted_issuer];
	bool		nulls[Natts_pg_trusted_issuer];
	NameData	role_claim;
	NameData	user_claim;
	Relation	rel;
	Oid			oid;
	HeapTuple	oldtup;
	HeapTuple	newtup;
	char	   *iss;

	check_issuer_admin();
	ensure_arg_not_null(fcinfo, 0, "iss");
	ensure_arg_not_null(fcinfo, 1, "jwks_uri");
	ensure_arg_not_null(fcinfo, 2, "aud");
	ensure_arg_not_null(fcinfo, 3, "role_claim");
	ensure_arg_not_null(fcinfo, 4, "user_claim");
	ensure_arg_not_null(fcinfo, 5, "max_token_lifetime");
	ensure_arg_not_null(fcinfo, 6, "claim list");
	ensure_arg_not_null(fcinfo, 8, "jwks_ttl");
	ensure_arg_not_null(fcinfo, 9, "enforce_exp");
	ensure_arg_not_null(fcinfo, 10, "enforce_aud");

	check_jwks_uri(text_to_cstring(PG_GETARG_TEXT_PP(1)));
	check_issuer_fields(PG_GETARG_INT32(5), PG_GETARG_NAME(4),
						PG_GETARG_ARRAYTYPE_P(6));
	if (PG_GETARG_INT32(8) < 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("jwks_ttl must not be negative")));

	iss = text_to_cstring(PG_GETARG_TEXT_PP(0));
	oldtup = SearchSysCache1(TRUSTEDISSUERISS, CStringGetTextDatum(iss));
	if (!HeapTupleIsValid(oldtup))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_OBJECT),
				 errmsg("trusted issuer \"%s\" does not exist", iss)));
	oid = ((Form_pg_trusted_issuer) GETSTRUCT(oldtup))->oid;

	rel = table_open(TrustedIssuerRelationId, RowExclusiveLock);
	fill_issuer_values(oid, values, nulls, &role_claim, &user_claim,
					   fcinfo);
	newtup = heap_form_tuple(RelationGetDescr(rel), values, nulls);
	CatalogTupleUpdate(rel, &oldtup->t_self, newtup);

	heap_freetuple(newtup);
	ReleaseSysCache(oldtup);
	table_close(rel, RowExclusiveLock);

	forget_issuer_keys(iss);

	PG_RETURN_VOID();
}

/*
 * pg_drop_trusted_issuer -- remove an issuer from the trusted list
 */
Datum
pg_drop_trusted_issuer(PG_FUNCTION_ARGS)
{
	Relation	rel;
	HeapTuple	tup;
	char	   *iss;

	check_issuer_admin();
	ensure_arg_not_null(fcinfo, 0, "iss");

	iss = text_to_cstring(PG_GETARG_TEXT_PP(0));

	rel = table_open(TrustedIssuerRelationId, RowExclusiveLock);
	tup = SearchSysCache1(TRUSTEDISSUERISS, CStringGetTextDatum(iss));
	if (!HeapTupleIsValid(tup))
		ereport(ERROR,
				(errcode(ERRCODE_UNDEFINED_OBJECT),
				 errmsg("trusted issuer \"%s\" does not exist", iss)));

	CatalogTupleDelete(rel, &tup->t_self);
	ReleaseSysCache(tup);
	table_close(rel, RowExclusiveLock);

	PG_RETURN_VOID();
}


static void
report_txn_failure(void)
{
	ereport(ERROR,
			(errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION),
			 errmsg("transaction identity token was rejected: %s", txn_failure),
			 errhint("Submit a new transaction identity token, submit an empty one, or run DISCARD ALL.")));
}

/*
 * identity_statement_start -- establish the transaction's context
 *
 * Called before each statement, inside its transaction.  A token that has
 * reached its expiry stops the statement instead of letting the request run
 * under a stale identity; so does a refused transaction-level token.
 */
void
identity_statement_start(void)
{
	IdentityContext *ident;

	context_in_xact = false;
	current_identity = NULL;

	if (txn_failure != NULL)
		report_txn_failure();

	ident = select_identity();
	if (ident == NULL)
		return;

	if (GetCurrentTimestamp() >= ident->expiry)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION),
				 errmsg("identity token has expired")));

	current_identity = ident;
	context_in_xact = true;
}

/*
 * identity_transaction_statement -- a transaction-control statement
 *
 * COMMIT, ROLLBACK and DISCARD must still run after the tokens have expired:
 * otherwise a transaction that reached the expiry could never be ended, and
 * connection-pool resets could never clear the tokens.  After a refused
 * transaction-level token only the statements that end a transaction or
 * reset the session run (allowed_after_failure).
 */
void
identity_transaction_statement(bool allowed_after_failure)
{
	IdentityContext *ident;

	context_in_xact = false;
	current_identity = NULL;

	if (txn_failure != NULL && !allowed_after_failure)
		report_txn_failure();

	ident = select_identity();
	if (ident == NULL)
		return;

	current_identity = ident;
	context_in_xact = true;
}

/*
 * identity_client_transaction_start -- a frontend request starts or continues
 * a transaction
 *
 * The pending transaction-level token now belongs to this transaction and is
 * dropped when it ends, even if no statement of it ran (for instance after a
 * syntax error).
 */
void
identity_client_transaction_start(void)
{
	if (txn_identity.active)
		txn_identity_used = true;
}

void
identity_transaction_end(void)
{
	context_in_xact = false;
	current_identity = NULL;
	if (txn_identity_used)
		clear_txn_identity();
}

/*
 * In a parallel worker: whether the leader's transaction has a context.
 * Workers do not carry the tokens; they only need to know that the leader's
 * privileges come from a context, so that their own permission checks skip
 * the same relations as the leader's.  Grant predicates are rewritten in
 * the leader, and claim functions are not parallel safe.
 */
static bool parallel_context_active = false;

void
identity_set_parallel_context(bool active)
{
	parallel_context_active = active;
}

/*
 * identity_context_active -- does the current transaction have a context?
 */
bool
identity_context_active(void)
{
	if (IsParallelWorker())
		return parallel_context_active;
	return context_in_xact && current_identity != NULL &&
		current_identity->active;
}

/*
 * identity_check_utility -- reject utility statements outside the whitelist
 *
 * Called from ProcessUtility for every utility statement, including the ones
 * run by SPI inside functions and procedures.  A connection that carries
 * tokens only reads and writes data; see the context-guard capability.
 */
void
identity_check_utility(Node *parsetree)
{
	const char *tag;

	if (!identity_context_active())
		return;

	switch (nodeTag(parsetree))
	{
		case T_VariableShowStmt:
		case T_ConstraintsSetStmt:
		case T_PrepareStmt:
		case T_ExecuteStmt:
		case T_DeallocateStmt:
		case T_FetchStmt:
		case T_ClosePortalStmt:
		case T_DiscardStmt:
		case T_CallStmt:
		case T_DoStmt:
		case T_LockStmt:
			return;

		case T_TransactionStmt:
			{
				TransactionStmt *stmt = (TransactionStmt *) parsetree;

				switch (stmt->kind)
				{
					case TRANS_STMT_BEGIN:
					case TRANS_STMT_START:
					case TRANS_STMT_COMMIT:
					case TRANS_STMT_ROLLBACK:
					case TRANS_STMT_SAVEPOINT:
					case TRANS_STMT_RELEASE:
					case TRANS_STMT_ROLLBACK_TO:
						return;
					default:
						break;
				}
				break;
			}

		case T_VariableSetStmt:
			{
				VariableSetStmt *stmt = (VariableSetStmt *) parsetree;

				/* SET TRANSACTION ... only: parameters themselves are frozen */
				if (stmt->kind == VAR_SET_MULTI && stmt->name != NULL &&
					(strcmp(stmt->name, "TRANSACTION") == 0 ||
					 strcmp(stmt->name, "TRANSACTION SNAPSHOT") == 0))
					return;
				break;
			}

		case T_ExplainStmt:
			{
				ExplainStmt *stmt = (ExplainStmt *) parsetree;

				if (IsA(stmt->query, Query) &&
					((Query *) stmt->query)->commandType == CMD_UTILITY)
					identity_check_utility(((Query *) stmt->query)->utilityStmt);
				return;
			}

		case T_DeclareCursorStmt:
			/* a WITH HOLD cursor would outlive the context */
			if (((DeclareCursorStmt *) parsetree)->options & CURSOR_OPT_HOLD)
				break;
			return;

		case T_CopyStmt:
			{
				CopyStmt   *stmt = (CopyStmt *) parsetree;

				/* only the client side of COPY */
				if (stmt->filename == NULL && !stmt->is_program)
					return;
				break;
			}

		default:
			break;
	}

	tag = GetCommandTagName(CreateCommandTag(parsetree));
	ereport(ERROR,
			(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
			 errmsg("%s is not allowed within an identity context", tag),
			 errdetail("A connection that carries identity tokens only reads and writes data."),
			 errhint("Use a connection without tokens for schema changes and administration.")));
}

/*
 * identity_check_outbound_connection -- refuse a server-side connection
 *
 * Called before a backend opens a libpq connection (dblink, postgres_fdw).
 */
void
identity_check_outbound_connection(void)
{
	if (identity_context_active())
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("a database connection cannot be established within an identity context")));
}

/*
 * get_identity_role_oids -- the data roles enabled by the current context
 *
 * Returns NIL when the transaction has no context.
 */
List *
get_identity_role_oids(void)
{
	if (!identity_context_active())
		return NIL;
	return current_identity->role_oids;
}

/*
 * identity_content_id -- content ID of the identity in use
 *
 * Within a statement this is the current transaction's context; otherwise
 * the identity the next transaction would use.  NULL when there is none.
 */
const char *
identity_content_id(void)
{
	IdentityContext *ident;

	ident = context_in_xact ? current_identity : select_identity();
	if (ident == NULL || !ident->active)
		return NULL;
	return ident->content_id;
}

/*
 * context_claims -- the claims included in the current transaction's
 * context, or NULL when there is no context
 */
static Jsonb *
context_claims(void)
{
	if (!identity_context_active() || IsParallelWorker())
		return NULL;
	return current_identity->claims_json;
}

/*
 * pg_claim_text -- a claim of the current context, like "claims ->> key"
 *
 * Strings are returned unquoted; other JSON values are returned as their
 * JSON text; a missing claim or no context gives NULL.
 */
Datum
pg_claim_text(PG_FUNCTION_ARGS)
{
	Jsonb	   *claims = context_claims();
	JsonbValue *v;
	char	   *key;

	if (claims == NULL)
		PG_RETURN_NULL();

	key = text_to_cstring(PG_GETARG_TEXT_PP(0));
	v = jsonb_lookup(claims, key);
	pfree(key);

	if (v == NULL || v->type == jbvNull)
		PG_RETURN_NULL();

	if (v->type == jbvString)
		PG_RETURN_TEXT_P(cstring_to_text_with_len(v->val.string.val,
												  v->val.string.len));

	{
		Jsonb	   *jb = JsonbValueToJsonb(v);
		char	   *out = JsonbToCString(NULL, &jb->root, VARSIZE(jb));

		PG_RETURN_TEXT_P(cstring_to_text(out));
	}
}

/*
 * pg_claim_json -- a claim of the current context, like "claims -> key"
 */
Datum
pg_claim_json(PG_FUNCTION_ARGS)
{
	Jsonb	   *claims = context_claims();
	JsonbValue *v;
	char	   *key;

	if (claims == NULL)
		PG_RETURN_NULL();

	key = text_to_cstring(PG_GETARG_TEXT_PP(0));
	v = jsonb_lookup(claims, key);
	pfree(key);

	if (v == NULL || v->type == jbvNull)
		PG_RETURN_NULL();

	PG_RETURN_JSONB_P(JsonbValueToJsonb(v));
}

/*
 * pg_context_info -- show the context of the current transaction
 *
 * Returns no row when the transaction has no context.  Raw tokens are not
 * part of the result.
 */
Datum
pg_context_info(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	TupleDesc	tupdesc;
	Tuplestorestate *tupstore;
	Datum		values[5];
	bool		nulls[5];
	ArrayType  *rolesarr;
	Datum	   *roledatums;
	int			nroles;
	int			i = 0;
	ListCell   *lc;

	InitMaterializedSRF(fcinfo, 0);
	tupdesc = rsinfo->setDesc;
	tupstore = rsinfo->setResult;

	if (!context_in_xact || current_identity == NULL ||
		!current_identity->active)
		return (Datum) 0;

	memset(nulls, false, sizeof(nulls));

	values[0] = CStringGetTextDatum(current_identity->content_id);
	values[1] = CStringGetTextDatum(current_identity->issuer);
	values[2] = CStringGetTextDatum(current_identity->subject);

	nroles = list_length(current_identity->roles);
	roledatums = palloc(sizeof(Datum) * (nroles > 0 ? nroles : 1));
	foreach(lc, current_identity->roles)
		roledatums[i++] = CStringGetTextDatum((char *) lfirst(lc));
	rolesarr = construct_array(roledatums, nroles, TEXTOID, -1, false,
							   TYPALIGN_INT);
	values[3] = PointerGetDatum(rolesarr);

	values[4] = DirectFunctionCall1(jsonb_in,
									CStringGetDatum(current_identity->claims_text));

	tuplestore_putvalues(tupstore, tupdesc, values, nulls);

	return (Datum) 0;
}
