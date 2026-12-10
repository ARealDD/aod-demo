/*-------------------------------------------------------------------------
 *
 * identity_test.c
 *	  Helper program for the identity context tests.
 *
 * Two modes:
 *
 * "identity_test gen <dir>" generates an RSA key pair and writes to <dir>:
 *	 jwks.json		 key set with k1
 *	 jwks_k2.json	 key set with k1 and k2
 *	 now			 the time the tokens were issued (Unix epoch)
 *	 tokens.json	 a map from a scenario name to a signed token
 *
 * "identity_test regress <dir>" writes the fixed data used by the datagrant
 * regression test: datagrant_jwks.json and datagrant_tokens.json, access
 * tokens valid for REGRESS_LIFETIME seconds.  Run it again (and commit the
 * two files) when the identities used by that test change.
 *
 * "identity_test issue <spec-file> <dir>" signs the tokens listed in a
 * specification file (see issue_tokens) and writes jwks.json and a psql
 * include file tokens.psql to <dir>.  The demo scenario uses it.
 *
 * "identity_test client <conninfo>" reads commands from stdin and prints
 * results, so that a test can change the connection's tokens outside SQL
 * (the dedicated protocol message has no SQL equivalent).  Commands:
 *
 *	 SQL <text>					execute a statement
 *	 SET <access-file|-> <user-file|->	submit or clear tokens
 *	 SLEEP <seconds>				wait
 *
 * Output lines are CONN, SET, RES, ROW, ERR.
 *
 * -------------------------------------------------------------------------
 */

#include "postgres_fe.h"

#include <fcntl.h>
#include <time.h>

#include "libpq-fe.h"

#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/evp.h>
#include <openssl/rsa.h>

/*
 * Lifetime of the regression test tokens: about 63 years, within the int4
 * max_token_lifetime of their issuer.
 */
#define REGRESS_LIFETIME INT64CONST(2000000000)

/* lifetime of the access_short token, in seconds */
#define SHORT_LIFETIME 20

static char *b64url(const unsigned char *data, int len);
static char *make_token(EVP_PKEY *key, const char *kid, const char *payload);

static void
usage(void)
{
	fprintf(stderr, "usage: identity_test gen <dir>\n");
	fprintf(stderr, "       identity_test regress <dir>\n");
	fprintf(stderr, "       identity_test issue <spec-file> <dir>\n");
	fprintf(stderr, "       identity_test client <conninfo>\n");
	exit(1);
}

/*
 * b64url -- base64url without padding
 */
static char *
b64url(const unsigned char *data, int len)
{
	static const char tbl[] =
		"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
	char	   *out = malloc((len + 2) / 3 * 4 + 1);
	int			i = 0,
				j = 0;

	while (i + 3 <= len)
	{
		unsigned long v = ((unsigned long) data[i] << 16) |
			((unsigned long) data[i + 1] << 8) | data[i + 2];

		out[j++] = tbl[(v >> 18) & 0x3f];
		out[j++] = tbl[(v >> 12) & 0x3f];
		out[j++] = tbl[(v >> 6) & 0x3f];
		out[j++] = tbl[v & 0x3f];
		i += 3;
	}
	if (len - i == 1)
	{
		unsigned long v = (unsigned long) data[i] << 16;

		out[j++] = tbl[(v >> 18) & 0x3f];
		out[j++] = tbl[(v >> 12) & 0x3f];
	}
	else if (len - i == 2)
	{
		unsigned long v = ((unsigned long) data[i] << 16) |
			((unsigned long) data[i + 1] << 8);

		out[j++] = tbl[(v >> 18) & 0x3f];
		out[j++] = tbl[(v >> 12) & 0x3f];
		out[j++] = tbl[(v >> 6) & 0x3f];
	}
	out[j] = '\0';
	return out;
}

/*
 * make_token -- sign "<header>.<payload>" and return the JWT
 */
static char *
make_token(EVP_PKEY *key, const char *kid, const char *payload)
{
	char		header[128];
	char	   *h,
			   *p,
			   *input,
			   *s;
	size_t		siglen = 0;
	unsigned char *sig;
	EVP_MD_CTX *ctx;
	size_t		outlen = 0;

	snprintf(header, sizeof(header),
			 "{\"alg\":\"RS256\",\"kid\":\"%s\",\"typ\":\"JWT\"}", kid);
	h = b64url((const unsigned char *) header, strlen(header));
	p = b64url((const unsigned char *) payload, strlen(payload));
	input = malloc(strlen(h) + strlen(p) + 2);
	sprintf(input, "%s.%s", h, p);

	ctx = EVP_MD_CTX_new();
	if (ctx == NULL ||
		EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, key) != 1 ||
		EVP_DigestSign(ctx, NULL, &outlen, (unsigned char *) input,
					   strlen(input)) != 1)
	{
		fprintf(stderr, "could not sign token\n");
		exit(1);
	}
	sig = malloc(outlen);
	if (EVP_DigestSign(ctx, sig, &outlen, (unsigned char *) input,
					   strlen(input)) != 1)
	{
		fprintf(stderr, "could not sign token\n");
		exit(1);
	}
	siglen = outlen;
	EVP_MD_CTX_free(ctx);

	s = b64url(sig, (int) siglen);

	free(h);
	free(p);
	free(sig);

	{
		char	   *jwt = malloc(strlen(input) + strlen(s) + 2);

		sprintf(jwt, "%s.%s", input, s);
		free(input);
		free(s);
		return jwt;
	}
}

static EVP_PKEY *
gen_rsa_key(void)
{
	EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
	EVP_PKEY   *key = NULL;

	if (ctx == NULL ||
		EVP_PKEY_keygen_init(ctx) != 1 ||
		EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, 2048) != 1 ||
		EVP_PKEY_keygen(ctx, &key) != 1)
	{
		fprintf(stderr, "could not generate RSA key\n");
		exit(1);
	}
	EVP_PKEY_CTX_free(ctx);
	return key;
}

static void
write_jwk(FILE *fp, const char *kid, EVP_PKEY *key)
{
	BIGNUM	   *n = NULL,
			   *e = NULL;
	unsigned char *nb,
			   *eb;
	int			nlen,
				elen;
	char	   *ns,
			   *es;

	if (EVP_PKEY_get_bn_param(key, OSSL_PKEY_PARAM_RSA_N, &n) != 1 ||
		EVP_PKEY_get_bn_param(key, OSSL_PKEY_PARAM_RSA_E, &e) != 1)
	{
		fprintf(stderr, "could not read RSA key\n");
		exit(1);
	}
	nlen = BN_num_bytes(n);
	elen = BN_num_bytes(e);
	nb = malloc(nlen);
	eb = malloc(elen);
	BN_bn2bin(n, nb);
	BN_bn2bin(e, eb);
	ns = b64url(nb, nlen);
	es = b64url(eb, elen);

	fprintf(fp,
			"{\"kty\":\"RSA\",\"kid\":\"%s\",\"use\":\"sig\","
			"\"alg\":\"RS256\",\"n\":\"%s\",\"e\":\"%s\"}",
			kid, ns, es);

	free(nb);
	free(eb);
	free(ns);
	free(es);
}

static void
write_jwks(const char *dir, const char *name, EVP_PKEY *key1, EVP_PKEY *key2)
{
	char		path[1024];
	FILE	   *fp;

	snprintf(path, sizeof(path), "%s/%s", dir, name);
	fp = fopen(path, "wb");
	if (fp == NULL)
	{
		fprintf(stderr, "could not write %s: %m\n", path);
		exit(1);
	}
	fprintf(fp, "{\"keys\":[");
	if (key1 != NULL)
		write_jwk(fp, "k1", key1);
	if (key2 != NULL)
	{
		if (key1 != NULL)
			fprintf(fp, ",");
		write_jwk(fp, "k2", key2);
	}
	fprintf(fp, "]}\n");
	fclose(fp);
}

static void
add_token(FILE *fp, bool *first, const char *name, EVP_PKEY *key,
		  const char *kid, const char *payload)
{
	char	   *jwt = make_token(key, kid, payload);

	fprintf(fp, "%s\n \"%s\": \"%s\"", *first ? "" : ",", name, jwt);
	*first = false;
	free(jwt);
}

static void
gen_tokens(const char *dir)
{
	EVP_PKEY   *key1 = gen_rsa_key();
	EVP_PKEY   *key2 = gen_rsa_key();
	char		path[1024];
	FILE	   *fp;
	long		now = (long) time(NULL);
	long		exp = now + 1800;
	char		payload[2048];
	bool		first = true;

	write_jwks(dir, "jwks.json", key1, NULL);
	write_jwks(dir, "jwks_k2.json", key1, key2);
	write_jwks(dir, "jwks_k2_only.json", NULL, key2);

	snprintf(path, sizeof(path), "%s/tokens.json", dir);
	fp = fopen(path, "wb");
	if (fp == NULL)
	{
		fprintf(stderr, "could not write %s: %m\n", path);
		exit(1);
	}
	fprintf(fp, "{");

#define ADD(name, kid, key, ...) \
	do { \
		snprintf(payload, sizeof(payload), __VA_ARGS__); \
		add_token(fp, &first, name, key, kid, payload); \
	} while (0)

	/* the context used by most tests */
	ADD("access", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"],"
		"\"client_id\":\"crm\",\"region\":\"east\"}", now, exp);
	/* same claims, written in a different order */
	ADD("access_reordered", "k1", key1,
		"{\"region\":\"east\",\"client_id\":\"crm\",\"roles\":[\"analyst\"],"
		"\"sub\":\"wang\",\"aud\":\"aod\",\"exp\":%ld,\"iat\":%ld,"
		"\"iss\":\"https://idp.example.com\"}", exp, now);
	ADD("user", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod-user\",\"sub\":\"wang\",\"roles\":[\"op_agent\"],"
		"\"region\":\"east\"}", now, exp);
	/* transaction-level end user tokens: another user, and a wrong azp */
	ADD("user_li", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod-user\",\"sub\":\"li\",\"roles\":[\"analyst\"],"
		"\"azp\":\"crm\",\"region\":\"west\"}", now, exp);
	ADD("user_azp_other", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod-user\",\"sub\":\"wang\",\"roles\":[\"op_agent\"],"
		"\"azp\":\"crm2\"}", now, exp);
	/* the same application renewed, and another application */
	ADD("access_renew", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"],"
		"\"client_id\":\"crm\",\"region\":\"east\"}", now + 60, exp + 60);
	ADD("access_report", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"report-bot\",\"roles\":[\"analyst\"],"
		"\"client_id\":\"report\"}", now, exp);
	ADD("access_roles_other", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"op_agent\"]}",
		now, exp);
	/* the user token audience is not checked */
	ADD("user_aud_other", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"other\",\"sub\":\"wang\",\"roles\":[\"op_agent\"],"
		"\"region\":\"east\"}", now, exp);

	/* failures */
	ADD("expired", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now - 7200, now - 3600);
	ADD("no_iat", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		exp);
	ADD("long_life", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now - 100, now + 7100);
	ADD("aud_mismatch", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"other\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp);
	ADD("aud_missing", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"sub\":\"wang\",\"roles\":[\"analyst\"]}", now, exp);
	ADD("no_exp", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now);
	ADD("aud_array", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":[\"other\",\"aod\"],\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp);
	ADD("nbf_future", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"nbf\":%ld,\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp, now + 120);
	ADD("nbf_near", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"nbf\":%ld,\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp, now + 10);
	ADD("empty_roles", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[]}", now, exp);
	ADD("no_roles", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\"}", now, exp);
	ADD("roles_not_array", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":\"analyst\"}", now, exp);
	ADD("unknown_role", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"nosuchrole\"]}",
		now, exp);
	ADD("untrusted_iss", "k1", key1,
		"{\"iss\":\"https://untrusted.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp);
	ADD("badsig", "k1", key2,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp);
	ADD("kid_miss", "k2", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, exp);
	/* signed with the second key, found only in jwks_k2.json */
	ADD("access_k2", "k2", key2,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"],"
		"\"client_id\":\"crm\",\"region\":\"east\"}", now, exp);
	/* the end user token must carry the user claim */
	ADD("user_no_sub", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod-user\",\"roles\":[\"op_agent\"]}", now, exp);

	/*
	 * Expires during a transaction: the test sleeps past exp.  The end user
	 * token outlives it, so the earliest exp is the access token's.
	 */
	ADD("access_short", "k1", key1,
		"{\"iss\":\"https://idp.example.com\",\"iat\":%ld,\"exp\":%ld,"
		"\"aud\":\"aod\",\"sub\":\"wang\",\"roles\":[\"analyst\"]}",
		now, now + SHORT_LIFETIME);

	fprintf(fp, "\n}\n");
	fclose(fp);

	snprintf(path, sizeof(path), "%s/now", dir);
	fp = fopen(path, "wb");
	if (fp == NULL)
	{
		fprintf(stderr, "could not write %s: %m\n", path);
		exit(1);
	}
	fprintf(fp, "%ld\n", now);
	fclose(fp);
}

/*
 * gen_regress -- key set and long-lived access tokens for the datagrant
 * regression test
 *
 * Issuer https://regress.example.com, audience "regress".  Each token names
 * one identity (sub) and the data roles it enables.
 */
static void
gen_regress(const char *dir)
{
	static const struct
	{
		const char *name;
		const char *sub;
		const char *roles;
	}			identities[] =
	{
		{"user", "regress_dg_user", "[\"dg_user\"]"},
		{"boss", "regress_dg_boss", "[\"dg_mgr\"]"},
		{"none", "regress_dg_none", "[\"dg_none\"]"},
		{"multi", "regress_dg_multi", "[\"dg_multi\"]"},
	};
	EVP_PKEY   *key = gen_rsa_key();
	int64		now = (int64) time(NULL);
	int64		exp = now + REGRESS_LIFETIME;
	char		path[1024];
	char		payload[1024];
	FILE	   *fp;
	bool		first = true;

	write_jwks(dir, "datagrant_jwks.json", key, NULL);

	snprintf(path, sizeof(path), "%s/datagrant_tokens.json", dir);
	fp = fopen(path, "wb");
	if (fp == NULL)
	{
		fprintf(stderr, "could not write %s: %m\n", path);
		exit(1);
	}
	fprintf(fp, "{");
	for (int i = 0; i < lengthof(identities); i++)
	{
		snprintf(payload, sizeof(payload),
				 "{\"iss\":\"https://regress.example.com\","
				 "\"iat\":" INT64_FORMAT ",\"exp\":" INT64_FORMAT ","
				 "\"aud\":\"regress\",\"sub\":\"%s\",\"roles\":%s}",
				 now, exp, identities[i].sub, identities[i].roles);
		add_token(fp, &first, identities[i].name, key, "k1", payload);
	}
	fprintf(fp, "\n}\n");
	fclose(fp);
}

/*
 * issue_tokens -- sign the tokens listed in a specification file
 *
 * The file has one directive per line ('#' starts a comment):
 *
 *	 iss <issuer>
 *	 aud <audience>
 *	 token <name> <claims as a JSON object, without iss, aud, iat and exp>
 *
 * Writes <dir>/jwks.json and <dir>/tokens.psql, the latter defining one
 * psql variable tok_<name> per token.  Tokens are valid for
 * REGRESS_LIFETIME seconds.
 */
static void
issue_tokens(const char *specfile, const char *dir)
{
	FILE	   *in;
	FILE	   *out;
	char		line[8192];
	char		iss[512] = "";
	char		aud[512] = "";
	char		path[1024];
	char		payload[9000];
	EVP_PKEY   *key = gen_rsa_key();
	int64		now = (int64) time(NULL);
	int64		exp = now + REGRESS_LIFETIME;
	int			lineno = 0;

	in = fopen(specfile, "rb");
	if (in == NULL)
	{
		fprintf(stderr, "could not read %s: %m\n", specfile);
		exit(1);
	}

	write_jwks(dir, "jwks.json", key, NULL);

	snprintf(path, sizeof(path), "%s/tokens.psql", dir);
	out = fopen(path, "wb");
	if (out == NULL)
	{
		fprintf(stderr, "could not write %s: %m\n", path);
		exit(1);
	}
	fprintf(out, "-- Generated by \"identity_test issue\"; do not edit.\n");

	while (fgets(line, sizeof(line), in) != NULL)
	{
		size_t		len = strlen(line);
		char	   *name;
		char	   *claims;
		char	   *jwt;

		lineno++;
		while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
			line[--len] = '\0';
		if (len == 0 || line[0] == '#')
			continue;

		if (strncmp(line, "iss ", 4) == 0)
			snprintf(iss, sizeof(iss), "%s", line + 4);
		else if (strncmp(line, "aud ", 4) == 0)
			snprintf(aud, sizeof(aud), "%s", line + 4);
		else if (strncmp(line, "token ", 6) == 0)
		{
			name = line + 6;
			claims = strchr(name, ' ');
			if (claims == NULL || iss[0] == '\0' || aud[0] == '\0')
			{
				fprintf(stderr, "%s:%d: token needs iss, aud and claims\n",
						specfile, lineno);
				exit(1);
			}
			*claims++ = '\0';
			while (*claims == ' ')
				claims++;
			if (claims[0] != '{' || claims[1] == '}')
			{
				fprintf(stderr, "%s:%d: claims must be a non-empty JSON object\n",
						specfile, lineno);
				exit(1);
			}

			snprintf(payload, sizeof(payload),
					 "{\"iss\":\"%s\",\"aud\":\"%s\","
					 "\"iat\":" INT64_FORMAT ",\"exp\":" INT64_FORMAT ",%s",
					 iss, aud, now, exp, claims + 1);
			jwt = make_token(key, "k1", payload);
			fprintf(out, "\\set tok_%s '%s'\n", name, jwt);
			free(jwt);
		}
		else
		{
			fprintf(stderr, "%s:%d: unknown directive\n", specfile, lineno);
			exit(1);
		}
	}

	fclose(in);
	fclose(out);
}

/*
 * read_token_file -- read a token from a file; "-" means NULL
 */
static char *
read_token_file(const char *path)
{
	FILE	   *fp;
	char	   *buf;
	size_t		n;

	if (strcmp(path, "-") == 0)
		return NULL;
	fp = fopen(path, "rb");
	if (fp == NULL)
	{
		fprintf(stderr, "could not read %s: %m\n", path);
		exit(1);
	}
	buf = malloc(65536);
	n = fread(buf, 1, 65535, fp);
	buf[n] = '\0';
	fclose(fp);
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
		buf[--n] = '\0';
	return buf;
}

static const char *
status_name(ExecStatusType status)
{
	switch (status)
	{
		case PGRES_EMPTY_QUERY:
			return "EMPTY";
		case PGRES_COMMAND_OK:
			return "COMMAND";
		case PGRES_TUPLES_OK:
			return "TUPLES";
		case PGRES_COPY_OUT:
			return "COPYOUT";
		case PGRES_COPY_IN:
			return "COPYIN";
		case PGRES_FATAL_ERROR:
			return "FATAL";
		default:
			return "OTHER";
	}
}

static char *
first_line(const char *msg)
{
	static char buf[1024];
	int			i = 0;

	while (msg[i] != '\0' && msg[i] != '\n' && i < (int) sizeof(buf) - 1)
	{
		buf[i] = msg[i];
		i++;
	}
	buf[i] = '\0';
	return buf;
}

static int
run_client(const char *conninfo)
{
	PGconn	   *conn;
	char		line[65536];

#ifdef WIN32
	/* the test matches output lines ending in a bare newline */
	_setmode(fileno(stdout), O_BINARY);
#endif

	conn = PQconnectdb(conninfo);

	if (PQstatus(conn) != CONNECTION_OK)
	{
		printf("CONN fail\n");
		printf("ERR %s\n", first_line(PQerrorMessage(conn)));
		fflush(stdout);
		PQfinish(conn);
		return 1;
	}
	printf("CONN ok\n");
	fflush(stdout);

	while (fgets(line, sizeof(line), stdin) != NULL)
	{
		size_t		len = strlen(line);

		while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
			line[--len] = '\0';
		if (len == 0)
			continue;

		if (strncmp(line, "SET ", 4) == 0)
		{
			char	   *access_path = line + 4;
			char	   *user_path = strchr(access_path, ' ');
			char	   *access_token;
			char	   *user_token;
			int			rc;

			if (user_path == NULL)
			{
				printf("SET fail\n");
				fflush(stdout);
				continue;
			}
			*user_path++ = '\0';
			access_token = read_token_file(access_path);
			user_token = read_token_file(user_path);
			rc = PQsetIdentity(conn, access_token, user_token);
			printf("SET %d\n", rc);
			free(access_token);
			free(user_token);
			if (!rc)
			{
				printf("ERR %s\n", first_line(PQerrorMessage(conn)));
				if (PQstatus(conn) == CONNECTION_BAD)
				{
					printf("DEAD\n");
					break;
				}
			}
		}
		else if (strncmp(line, "TXN ", 4) == 0)
		{
			/* queue a transaction-level token; no reply is awaited */
			char	   *user_token = read_token_file(line + 4);
			int			rc = PQsetTransactionIdentity(conn, user_token);

			printf("TXN %d\n", rc);
			free(user_token);
		}
		else if (strncmp(line, "PIPE ", 5) == 0)
		{
			/*
			 * PIPE <token file|-> <sql>: in pipeline mode, queue the token
			 * and the query with the extended protocol, then one Sync.
			 */
			char	   *path = line + 5;
			char	   *sql = strchr(path, ' ');
			char	   *user_token;
			PGresult   *res;
			bool		done = false;

			if (sql == NULL)
			{
				printf("PIPE fail\n");
				fflush(stdout);
				continue;
			}
			*sql++ = '\0';
			user_token = read_token_file(path);

			if (!PQenterPipelineMode(conn) ||
				!PQsetTransactionIdentity(conn, user_token) ||
				!PQsendQueryParams(conn, sql, 0, NULL, NULL, NULL, NULL, 0) ||
				!PQpipelineSync(conn))
			{
				printf("PIPE fail\n");
				printf("ERR %s\n", first_line(PQerrorMessage(conn)));
				free(user_token);
				fflush(stdout);
				continue;
			}
			free(user_token);

			while (!done)
			{
				res = PQgetResult(conn);
				if (res == NULL)
					continue;	/* end of one query's results */
				switch (PQresultStatus(res))
				{
					case PGRES_PIPELINE_SYNC:
						done = true;
						break;
					case PGRES_TUPLES_OK:
					case PGRES_COMMAND_OK:
						printf("RES %s %d\n", status_name(PQresultStatus(res)),
							   PQntuples(res));
						for (int r = 0; r < PQntuples(res); r++)
						{
							printf("ROW ");
							for (int c = 0; c < PQnfields(res); c++)
								printf("%s%s", c > 0 ? "|" : "",
									   PQgetvalue(res, r, c));
							printf("\n");
						}
						break;
					default:
						printf("RES %s\n", status_name(PQresultStatus(res)));
						printf("ERR %s\n", first_line(PQresultErrorMessage(res)));
						if (PQstatus(conn) == CONNECTION_BAD)
							done = true;
						break;
				}
				PQclear(res);
			}
			PQexitPipelineMode(conn);
			if (PQstatus(conn) == CONNECTION_BAD)
			{
				printf("DEAD\n");
				break;
			}
		}
		else if (strncmp(line, "SLEEP ", 6) == 0)
		{
			pg_usleep(atol(line + 6) * 1000000L);
			printf("SLEPT\n");
		}
		else if (strncmp(line, "SQL ", 4) == 0)
		{
			PGresult   *res = PQexec(conn, line + 4);

			if (res == NULL ||
				(PQresultStatus(res) != PGRES_TUPLES_OK &&
				 PQresultStatus(res) != PGRES_COMMAND_OK))
			{
				printf("RES %s\n",
					   res == NULL ? "NULL" : status_name(PQresultStatus(res)));
				printf("ERR %s\n",
					   first_line(res == NULL ? PQerrorMessage(conn) :
								  PQresultErrorMessage(res)));
				if (res != NULL)
					PQclear(res);
				/* once the connection is gone, nothing else can run */
				if (PQstatus(conn) == CONNECTION_BAD)
				{
					printf("DEAD\n");
					break;
				}
			}
			else
			{
				int			nrows = PQntuples(res);

				printf("RES %s %d\n", status_name(PQresultStatus(res)), nrows);
				for (int r = 0; r < nrows; r++)
				{
					printf("ROW ");
					for (int c = 0; c < PQnfields(res); c++)
						printf("%s%s", c > 0 ? "|" : "",
							   PQgetvalue(res, r, c));
					printf("\n");
				}
				PQclear(res);
			}
		}
		else
		{
			printf("ERR unknown command\n");
		}
		fflush(stdout);
	}

	PQfinish(conn);
	return 0;
}

int
main(int argc, char **argv)
{
	if (argc < 3)
		usage();

	if (strcmp(argv[1], "gen") == 0)
	{
		gen_tokens(argv[2]);
		return 0;
	}
	if (strcmp(argv[1], "regress") == 0)
	{
		gen_regress(argv[2]);
		return 0;
	}
	if (strcmp(argv[1], "issue") == 0)
	{
		if (argc < 4)
			usage();
		issue_tokens(argv[2], argv[3]);
		return 0;
	}
	if (strcmp(argv[1], "client") == 0)
		return run_client(argv[2]);

	usage();
	return 1;
}
