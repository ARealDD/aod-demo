--
-- CONTEXT_GUARD
-- A connection that carries identity tokens only reads and writes data:
-- utility statements outside a whitelist, session parameter changes,
-- WITH HOLD cursors, two-phase commit, large object creation and outbound
-- connections are refused.  See the context-guard capability.
--

\getenv abs_srcdir PG_ABS_SRCDIR
\set cg_jwks 'file://' :abs_srcdir '/data/datagrant_jwks.json'
\set cg_tokens :abs_srcdir '/data/datagrant_tokens.json'

SELECT pg_create_trusted_issuer('https://regress.example.com', :'cg_jwks',
       'regress', 'roles', 'sub', 2000000000, ARRAY['sub'], NULL, 300, true, true);
CREATE DATA ROLE dg_user;
CREATE TABLE cg_t (id int, note text);
INSERT INTO cg_t VALUES (1, 'n1'), (2, 'n2');
GRANT SELECT, INSERT ON cg_t TO PUBLIC;
CREATE MATERIALIZED VIEW cg_mv AS SELECT 1 AS a;
CREATE FUNCTION cg_fn() RETURNS text LANGUAGE sql SET search_path = pg_catalog
  AS $$ SELECT current_setting('search_path') $$;

SELECT current_user AS cg_su, t->>'user' AS cg_tok
  FROM (SELECT pg_read_file(:'cg_tokens')::jsonb AS t) s \gset
\set cg_conn 'postgresql:///' :DBNAME '?host=' :HOST '&port=' :PORT '&user=regress_dg_app'
\set as_su :cg_conn '&user=' :cg_su
\set as_app :cg_conn
\set as_cg :cg_conn '&identity_token=' :cg_tok
\set as_cg_seqoff :as_cg '&options=-c%20enable_seqscan%3Doff'

\c :as_cg
SELECT subject, roles FROM pg_context_info();

-- Whitelisted: queries and data modification
SELECT * FROM cg_t ORDER BY id;
INSERT INTO cg_t VALUES (3, 'n3');
SELECT count(*) FROM cg_t;

-- Whitelisted: session control
BEGIN;
SHOW search_path;
SET TRANSACTION READ ONLY;
COMMIT;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SHOW transaction_isolation;
COMMIT;
PREPARE q AS SELECT id FROM cg_t ORDER BY id;
EXECUTE q;
DEALLOCATE q;
BEGIN;
DECLARE c CURSOR FOR SELECT id FROM cg_t ORDER BY id;
FETCH ALL FROM c;
COMMIT;
BEGIN;
LOCK TABLE cg_t IN ACCESS SHARE MODE;
COMMIT;
COPY (SELECT 1) TO STDOUT;
COPY cg_t FROM stdin;
4	n4
\.
COPY cg_t (id) TO STDOUT;

-- Not whitelisted: schema and administration
CREATE TABLE cg_x (a int);
CREATE TEMP TABLE cg_tmp AS SELECT 1;
SELECT 1 AS a INTO cg_into;
EXPLAIN (ANALYZE, COSTS OFF) CREATE TABLE cg_ex AS SELECT 1;
DO $$ BEGIN EXECUTE 'CREATE TABLE cg_do (a int)'; END $$;
VACUUM cg_t;
ANALYZE cg_t;
TRUNCATE cg_t;
LOAD 'cg_nosuchmodule';
LISTEN cg_channel;
NOTIFY cg_channel;
CHECKPOINT;
CREATE DATA ROLE cg_x;
COMMENT ON TABLE cg_t IS 'x';
REFRESH MATERIALIZED VIEW cg_mv;
COPY cg_t TO '/nonexistent/cg.txt';

-- Parameters are frozen
SET search_path = public;
SET enable_seqscan = off;
SET LOCAL work_mem = '64MB';
SELECT set_config('work_mem', '64MB', false);
RESET ALL;
RESET ROLE;
SET ROLE regress_dg_app;
SET SESSION AUTHORIZATION regress_dg_app;
SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY;
SHOW work_mem;
SHOW search_path;

-- Parameters given with the connection are in place
\c :as_cg_seqoff
SHOW enable_seqscan;
\c :as_cg

-- A function's own SET clause is allowed and restored on return
SELECT cg_fn();
SHOW search_path;

-- WITH HOLD cursors and two-phase commit do not outlive the context
BEGIN;
DECLARE h CURSOR WITH HOLD FOR SELECT 1;
ROLLBACK;
BEGIN;
PREPARE TRANSACTION 'cg';
ROLLBACK;

-- Large objects are database objects
SELECT lo_create(0);
SELECT lo_from_bytea(0, 'x');

-- DISCARD ALL is allowed: it drops the end user tokens; this connection's
-- token is the application credential, which stays
DISCARD ALL;
SELECT count(*) FROM pg_context_info();

-- Without a context the same statements work
\c :as_app
CREATE TEMP TABLE cg_tmp (a int);
DROP TABLE cg_tmp;

-- A large object created without a context can be read with one
SELECT lo_from_bytea(0, 'payload') AS cg_lo \gset
\c :as_cg
SELECT lo_get(:cg_lo);
\c :as_app
SELECT lo_unlink(:cg_lo);

\c :as_su
DROP TABLE cg_t;
DROP MATERIALIZED VIEW cg_mv;
DROP FUNCTION cg_fn();
DROP DATA ROLE dg_user;
SELECT pg_drop_trusted_issuer('https://regress.example.com');
