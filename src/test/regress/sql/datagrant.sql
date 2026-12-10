--
-- DATAGRANT
-- Cell-level access control: data grants (rows x columns rectangles,
-- combined with OR) and data filters (combined with AND).
--
-- Data grants are granted to data roles and judged by the identity context
-- of the session.  The test switches between a superuser connection (setup,
-- no context) and connections of the login role regress_dg_app, with or
-- without an access token.  The tokens are fixed test data
-- (data/datagrant_tokens.json, signed with the key in
-- data/datagrant_jwks.json; regenerate both with "identity_test regress").
--

\getenv abs_srcdir PG_ABS_SRCDIR
\set dg_jwks 'file://' :abs_srcdir '/data/datagrant_jwks.json'
\set dg_tokens :abs_srcdir '/data/datagrant_tokens.json'

SELECT pg_create_trusted_issuer('https://regress.example.com', :'dg_jwks',
       'regress', 'roles', 'sub', 2000000000, ARRAY['sub'], NULL, 300, true, true);
CREATE DATA ROLE dg_user;
CREATE DATA ROLE dg_mgr;
CREATE DATA ROLE dg_none;
-- regress_dg_app is a plain login role created by pg_regress (--create-role)

SELECT current_user AS dg_su,
       t->>'user' AS dg_tok_user, t->>'boss' AS dg_tok_boss,
       t->>'none' AS dg_tok_none, t->>'multi' AS dg_tok_multi
  FROM (SELECT pg_read_file(:'dg_tokens')::jsonb AS t) s \gset
\set dg_conn 'postgresql:///' :DBNAME '?host=' :HOST '&port=' :PORT
-- the superuser, for setup
\set as_su :dg_conn '&user=' :dg_su
-- the login role without a context
\set as_app :dg_conn '&user=regress_dg_app'
-- the login role with a context; the token names the enabled data roles:
-- user -> dg_user, boss -> dg_mgr, none -> dg_none, multi -> dg_multi
\set as_user :as_app '&identity_token=' :dg_tok_user
\set as_boss :as_app '&identity_token=' :dg_tok_boss
\set as_none :as_app '&identity_token=' :dg_tok_none
\set as_multi :as_app '&identity_token=' :dg_tok_multi
-- planner settings come with the connection: a context freezes parameters
\set as_user_seqoff :as_user '&options=-c%20enable_seqscan%3Doff'
\set as_user_nloff :as_user '&options=-c%20enable_nestloop%3Doff'

CREATE TABLE dg_t (id int PRIMARY KEY, x int, y int, a text, b text, c text);
INSERT INTO dg_t VALUES
  (1,  1, -1, 'a1', 'b1', 'c1'),
  (2, -1,  1, 'a2', 'b2', 'c2'),
  (3,  1,  1, 'a3', 'b3', 'c3'),
  (4, -1, -1, 'a4', 'b4', 'c4'),
  (5, NULL, 1, 'a5', 'b5', 'c5'),
  (6,  1, -1, 'a6', NULL, 'c6');
CREATE TABLE dg_u (b text);
INSERT INTO dg_u VALUES ('b1'), ('b2'), ('zz');
GRANT SELECT, INSERT, UPDATE, DELETE ON dg_t, dg_u TO PUBLIC;
CREATE FUNCTION dg_leak(text) RETURNS bool LANGUAGE plpgsql COST 0.0000001
  AS $$ BEGIN RAISE NOTICE 'saw %', $1; RETURN true; END $$;

-- Two rectangles: G1 = {id,a,b} x (x > 0), G2 = {id,a,c} x (y > 0)
CREATE DATA GRANT g1 AS SELECT (id, a, b) ON dg_t WHERE (x > 0) TO dg_user;
CREATE DATA GRANT g2 AS SELECT (id, a, c) ON dg_t WHERE (y > 0) TO dg_user;
-- A manager role sees everything (the default privilege list is SELECT)
CREATE DATA GRANT g_mgr AS SELECT ON dg_t TO dg_mgr;

SELECT dgname, dgkind, dgcmd, r.drname AS grantee, dgexcept, dgcols
  FROM pg_datagrant d JOIN pg_datarole r ON r.oid = d.dgrole
 WHERE dgrelid = 'dg_t'::regclass ORDER BY dgname, dgcmd;

-- Not enforced until data_grants_only is set
\c :as_user
SELECT count(*) FROM dg_t;
\c :as_su
ALTER TABLE dg_t SET (data_grants_only = on);

-- Without a context the owner (and superusers) are exempt ...
SELECT * FROM dg_t ORDER BY id;
-- ... and other users have no data roles: no rows
\c :as_app
SELECT count(*) FROM dg_t;

-- The union of the two rectangles, projected column by column:
-- x, y are covered by no grant (NULL); id, a by both (visible on all rows);
-- b only where x > 0, c only where y > 0; row 4 matches neither grant.
\c :as_user
SELECT * FROM dg_t ORDER BY id;

-- Signature simplification: id and a are not wrapped, x and y are constants
EXPLAIN (VERBOSE, COSTS OFF) SELECT * FROM dg_t;

-- Telling masked NULLs from real NULLs (row 6 has a real NULL in b)
SELECT id, b, is_column_authorized(b) AS b_ok, c, is_column_authorized(c) AS c_ok,
       is_column_authorized(id) AS id_ok, is_column_authorized(x) AS x_ok
  FROM dg_t ORDER BY id;
-- Filtering on what one can do, not only what one can see
SELECT id FROM dg_t WHERE is_column_authorized(c) ORDER BY id;

-- Masking happens when the table is read: predicates, ordering, joins and
-- grouping only ever see masked values
SELECT id FROM dg_t WHERE b = 'b2';
SELECT id FROM dg_t WHERE x = -1;
SELECT id, b FROM dg_t ORDER BY b NULLS FIRST, id;
SELECT u.b FROM dg_u u JOIN dg_t t ON t.b = u.b ORDER BY 1;
SELECT c, count(*) FROM dg_t GROUP BY c ORDER BY c;
SELECT count(*), count(b), count(c), count(x) FROM dg_t;

-- A leaky function only sees masked values, and only rows passing R
SELECT id FROM dg_t WHERE dg_leak(a || '/' || coalesce(b, '-')) ORDER BY id;

-- Sub-queries, CTEs, outer references, whole-row references, joins
SELECT s.id, s.b FROM (SELECT * FROM dg_t) s ORDER BY 1;
WITH w AS (SELECT * FROM dg_t) SELECT id, c FROM w ORDER BY 1;
SELECT t.id, (SELECT count(*) FROM dg_u u WHERE u.b = t.b) AS n
  FROM dg_t t ORDER BY 1;
SELECT u.b FROM dg_u u WHERE EXISTS (SELECT 1 FROM dg_t t WHERE t.b = u.b)
  ORDER BY 1;
SELECT row_to_json(t) FROM dg_t t ORDER BY id;
SELECT u.b, t.c, t IS NULL AS t_null, row_to_json(t)
  FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b ORDER BY 1;
SELECT * FROM dg_t JOIN dg_u USING (b) ORDER BY id;
SELECT id, t2.c FROM dg_t t1 JOIN LATERAL (SELECT t1.c) t2 ON true ORDER BY id;

-- Unprotected tables: is_column_authorized is always true
SELECT b, is_column_authorized(b) FROM dg_u ORDER BY b;
-- ... and its argument must be a column
SELECT is_column_authorized(b || 'x') FROM dg_t;
\c :as_su

-- Views: in a context both kinds of view are judged by the context, whatever
-- the view's owner (here a superuser)
CREATE VIEW dg_v_owner AS SELECT id, b, c FROM dg_t;
CREATE VIEW dg_v_invoker WITH (security_invoker) AS SELECT id, b, c FROM dg_t;
GRANT SELECT ON dg_v_owner, dg_v_invoker TO PUBLIC;
\c :as_user
SELECT * FROM dg_v_owner ORDER BY id;
SELECT * FROM dg_v_invoker ORDER BY id;
-- is_column_authorized only accepts direct table columns (not view columns)
SELECT is_column_authorized(c) FROM dg_v_invoker;

-- Roles come from the context: dg_mgr sees everything
\c :as_boss
SELECT * FROM dg_t ORDER BY id;
-- A context whose roles have no grant: no rows
\c :as_none
SELECT count(*) FROM dg_t;
\c :as_su

-- Filters narrow rows and keep only the listed columns
CREATE DATA GRANT FILTER f1 AS SELECT (id, a, c) ON dg_t WHERE (id <> 3) TO dg_user;
\c :as_user
SELECT * FROM dg_t ORDER BY id;
\c :as_su
DROP DATA GRANT f1 ON dg_t;

-- Implication: G3 = {id,v} x (k > 0), G4 = {id,w} x (k > 10).
-- v needs no masking because k > 10 implies k > 0; w does.
CREATE TABLE dg_s (id int, k int, v text, w text);
INSERT INTO dg_s VALUES (1, 5, 'v1', 'w1'), (2, 20, 'v2', 'w2'), (3, -1, 'v3', 'w3');
GRANT SELECT ON dg_s TO PUBLIC;
ALTER TABLE dg_s SET (data_grants_only = on);
CREATE DATA GRANT g3 AS SELECT (id, v) ON dg_s WHERE (k > 0) TO dg_user;
CREATE DATA GRANT g4 AS SELECT (id, w) ON dg_s WHERE (k > 10) TO dg_user;
-- "All columns except k"
CREATE DATA GRANT g5 AS SELECT (ALL COLUMNS EXCEPT k) ON dg_s TO dg_mgr;
\c :as_user
EXPLAIN (VERBOSE, COSTS OFF) SELECT * FROM dg_s;
SELECT * FROM dg_s ORDER BY id;
\c :as_boss
SELECT * FROM dg_s ORDER BY id;

-- Data modification without any grant for the operation is an error
\c :as_user
UPDATE dg_t SET a = 'z';
DELETE FROM dg_t;
INSERT INTO dg_t VALUES (9, 1, 1, 'a9', 'b9', 'c9');
COPY dg_t FROM stdin;
\.
-- Reading protected tables as a source writes masked values
INSERT INTO dg_u SELECT b FROM dg_t WHERE id IN (1, 2);
SELECT * FROM dg_u ORDER BY b NULLS FIRST;
-- temporary objects are refused within a context (see context_guard)
CREATE TEMP TABLE dg_copy AS SELECT * FROM dg_t;
COPY dg_t TO stdout;
COPY dg_t (id, c) TO stdout;
\c :as_su

-- Registration checks
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > (SELECT 0)) TO dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > random()) TO dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (count(*) > 0) TO dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > 0) garbage TO dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (nope > 0) TO dg_user;
CREATE DATA GRANT bad AS SELECT (nope) ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT (ctid) ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_v_owner TO dg_user;
-- privilege lists
CREATE DATA GRANT bad AS SELECT, select ON dg_t TO dg_user;
CREATE DATA GRANT bad AS DELETE (a) ON dg_t TO dg_user;
CREATE DATA GRANT bad AS TRUNCATE ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT a ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT (a,) ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT (ALL COLUMNS a) ON dg_t TO dg_user;
CREATE DATA GRANT bad AS SELECT UPDATE ON dg_t TO dg_user;
CREATE DATA GRANT g1 AS SELECT ON dg_t TO dg_user;
DROP DATA GRANT nope ON dg_t;
-- grantees are data roles: PUBLIC and database roles are refused
CREATE DATA GRANT bad AS SELECT ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT ON dg_t TO regress_dg_app;
-- only the table owner (or a superuser) can register
\c :as_user
CREATE DATA GRANT bad AS SELECT ON dg_t TO dg_user;
\c :as_su

-- Multiple grantees, OR REPLACE and the catalog view
CREATE DATA ROLE dg_multi;
CREATE DATA GRANT multi AS SELECT (id, v) ON dg_s WHERE (k > 0)
  TO dg_user, dg_multi;
\c :as_user
SELECT id, v FROM dg_s ORDER BY id;
\c :as_multi
SELECT id, v FROM dg_s ORDER BY id;
\c :as_su
SELECT grantname, kind, grantee, cmd, cols, excluded, predicate
  FROM pg_data_grants WHERE tablename = 'dg_s' ORDER BY 1, 3, 4;
CREATE OR REPLACE DATA GRANT multi AS SELECT (id, w) ON dg_s WHERE (k > 10)
  TO dg_multi;
SELECT grantname, grantee, cmd, cols, excluded, predicate
  FROM pg_data_grants WHERE grantname = 'multi' ORDER BY 1, 2;
-- a data role holding a grant cannot be dropped
DROP DATA ROLE dg_multi;
DROP DATA GRANT multi ON dg_s;
DROP DATA GRANT IF EXISTS multi ON dg_s;
DROP DATA ROLE dg_multi;

--
-- Write path
--
-- Row-level example: G = SELECT (id, owner, phone) + UPDATE (phone, owner)
-- on the rows whose owner is the subject of the context.
CREATE TABLE dg_emp (id int, owner name, phone text, salary int);
INSERT INTO dg_emp VALUES (1, 'regress_dg_user', 'p1', 100),
                          (2, 'regress_dg_boss', 'p2', 200);
GRANT SELECT, INSERT, UPDATE, DELETE ON dg_emp TO PUBLIC;
ALTER TABLE dg_emp SET (data_grants_only = on);
CREATE DATA GRANT own
  AS SELECT (id, owner, phone), UPDATE (phone, owner)
  ON dg_emp WHERE (owner = claim_text('sub')) TO dg_user;
SELECT dgname, dgcmd, dgcols FROM pg_datagrant
  WHERE dgrelid = 'dg_emp'::regclass ORDER BY dgcmd;
\c :as_user
SELECT claim_text('sub');
SELECT * FROM dg_emp ORDER BY id;
-- only the visible, writable row is updated; the other row is skipped
UPDATE dg_emp SET phone = 'x';
-- salary is not writable: the row is skipped (no error)
UPDATE dg_emp SET phone = 'y', salary = 0;
-- the new row must stay within the grant: transferring it is an error
UPDATE dg_emp SET owner = 'regress_dg_boss';
-- no DELETE or INSERT grant at all: error
DELETE FROM dg_emp;
INSERT INTO dg_emp VALUES (3, 'regress_dg_user', 'p3', 300);
\c :as_su
SELECT * FROM dg_emp ORDER BY id;

-- Cell-level example:
--   g1 = SELECT, UPDATE (id, c1, c2)                         WHERE c1 > 10
--   g2 = SELECT, UPDATE (id, c2), INSERT (id, k, c2), DELETE  WHERE k = 1
-- Row 1 matches g1, row 2 matches g2 (c1 masked), row 3 matches none.
CREATE TABLE dg_w (id int, k int, c1 int, c2 int);
INSERT INTO dg_w VALUES (1, 0, 20, 5), (2, 1, 5, 5), (3, 0, 5, 5);
GRANT SELECT, INSERT, UPDATE, DELETE ON dg_w TO PUBLIC;
ALTER TABLE dg_w SET (data_grants_only = on);
CREATE DATA GRANT g1
  AS SELECT (id, c1, c2), UPDATE (id, c1, c2)
  ON dg_w WHERE (c1 > 10) TO dg_user;
CREATE DATA GRANT g2
  AS SELECT (id, c2), UPDATE (id, c2), INSERT (id, k, c2), DELETE
  ON dg_w WHERE (k = 1) TO dg_user;
\c :as_user
SELECT * FROM dg_w ORDER BY id;
-- WHERE sees masked values, like SELECT: row 2 is not selected
BEGIN;
UPDATE dg_w SET c2 = 0 WHERE c1 > 0 RETURNING *;
ROLLBACK;
-- a SET expression reading a masked cell is an error ...
UPDATE dg_w SET c2 = c1 WHERE id IN (1, 2);
UPDATE dg_w SET c2 = coalesce(c1, 0) WHERE id = 2;
-- ... unless such rows are excluded explicitly
BEGIN;
UPDATE dg_w SET c2 = c1 WHERE id IN (1, 2) AND is_column_authorized(c1)
  RETURNING id, c2;
ROLLBACK;
-- reading a readable cell is fine
BEGIN;
UPDATE dg_w SET c2 = c2 + 1 WHERE id = 2 RETURNING *;
ROLLBACK;
-- a column that is not readable at all cannot be read in WHERE or SET
UPDATE dg_w SET c2 = 0 WHERE k = 1;
UPDATE dg_w SET c2 = k WHERE id = 2;
-- post-check: the updated cells must stay within the grants
UPDATE dg_w SET c1 = 5 WHERE id = 1;
EXPLAIN (VERBOSE, COSTS OFF) UPDATE dg_w SET c2 = c1 + c2 WHERE c1 > 0;
-- what each cell allows
SELECT id, is_column_authorized(c1, 'UPDATE') AS upd_c1,
       is_column_authorized(c2, 'UPDATE') AS upd_c2,
       is_column_authorized(k, 'INSERT') AS ins_k
  FROM dg_w ORDER BY id;
SELECT is_column_authorized(c1, 'DELETE') FROM dg_w;
-- DELETE: rows that are visible and satisfy a DELETE grant
BEGIN;
DELETE FROM dg_w RETURNING *;
ROLLBACK;
-- INSERT: the new row and its written columns must satisfy an INSERT grant;
-- RETURNING masks like SELECT
BEGIN;
INSERT INTO dg_w (id, k, c2) VALUES (9, 1, 9) RETURNING *;
ROLLBACK;
INSERT INTO dg_w (id, k, c2) VALUES (9, 0, 9);
INSERT INTO dg_w (id, k, c1) VALUES (9, 1, 9);
-- unsupported statements
INSERT INTO dg_w (id, k, c2) VALUES (9, 1, 9) ON CONFLICT DO NOTHING;
MERGE INTO dg_w USING (VALUES (1)) v(x) ON dg_w.id = v.x
  WHEN MATCHED THEN UPDATE SET c2 = 0;
\c :as_su
SELECT * FROM dg_w ORDER BY id;

-- RETURNING hides a row that is no longer readable after the update, even
-- when no column is masked
CREATE TABLE dg_r (id int, status text, note text);
INSERT INTO dg_r VALUES (1, 'open', 'n1');
GRANT SELECT, UPDATE ON dg_r TO PUBLIC;
ALTER TABLE dg_r SET (data_grants_only = on);
CREATE DATA GRANT gs AS SELECT ON dg_r WHERE (status = 'open') TO dg_user;
CREATE DATA GRANT gu AS UPDATE (status) ON dg_r TO dg_user;
\c :as_user
BEGIN;
UPDATE dg_r SET status = 'closed' RETURNING *;
ROLLBACK;
\c :as_su
DROP TABLE dg_r;

-- Filters only apply to SELECT (as in Oracle).  They narrow UPDATE and
-- DELETE indirectly, since only readable rows can be modified, but neither
-- the columns they drop nor their row condition restrict what is written.
CREATE TABLE dg_f (id int, region text, note text, memo text);
INSERT INTO dg_f VALUES (1, 'east', 'n1', 'm1'), (2, 'west', 'n2', 'm2');
GRANT SELECT, INSERT, UPDATE ON dg_f TO PUBLIC;
ALTER TABLE dg_f SET (data_grants_only = on);
CREATE DATA GRANT g AS SELECT, INSERT, UPDATE ON dg_f TO dg_user;
CREATE DATA GRANT FILTER f AS SELECT (id, region, note)
  ON dg_f WHERE (region = 'east') TO dg_user;
\c :as_user
SELECT * FROM dg_f ORDER BY id;
BEGIN;
-- memo is writable though not readable; row 2 is not readable: skipped
UPDATE dg_f SET memo = 'x' RETURNING *;
-- moving a row out of the filter, or inserting outside it, is allowed
UPDATE dg_f SET region = 'west' WHERE id = 1 RETURNING *;
INSERT INTO dg_f VALUES (3, 'west', 'n3', 'm3') RETURNING *;
SELECT * FROM dg_f ORDER BY id;
ROLLBACK;
\c :as_su
DROP TABLE dg_f;

-- Updates through a security_invoker view are checked like direct ones
CREATE VIEW dg_wv WITH (security_invoker) AS SELECT * FROM dg_w;
GRANT SELECT, UPDATE ON dg_wv TO PUBLIC;
\c :as_user
BEGIN;
UPDATE dg_wv SET c2 = 0 RETURNING *;
ROLLBACK;
UPDATE dg_wv SET c2 = c1;
\c :as_su
DROP VIEW dg_wv;

--
-- Optimization (OPT): strict, leakproof conditions on partially readable
-- columns are rewritten onto the raw column, so indexes can be used.
-- The optimization must not change results: each query below is checked
-- against its fixed expected output (OPT-1).
CREATE FUNCTION dg_echo(text) RETURNS text LANGUAGE plpgsql COST 0.0000001
  AS $$ BEGIN RAISE NOTICE 'echo saw %', $1; RETURN $1; END $$;
CREATE INDEX dg_t_b_idx ON dg_t (b);
-- a table without data grants, for a user-written CASE of the masking shape
CREATE TABLE dg_plain (k int, v text);
INSERT INTO dg_plain VALUES (1, 'b1'), (-1, 'b1'), (NULL, 'b1');
CREATE INDEX dg_plain_v_idx ON dg_plain (v);
GRANT SELECT ON dg_plain TO PUBLIC;
\c :as_user
-- covered: comparisons, IN, AND/OR nesting, joins, outer references
SELECT id FROM dg_t WHERE b = 'b1';
SELECT id FROM dg_t WHERE b = 'b2';
SELECT id FROM dg_t WHERE b <> 'b1';
SELECT id FROM dg_t WHERE b IN ('b1', 'b2', 'b3');
SELECT id FROM dg_t WHERE b > 'b1' OR c = 'c2';
SELECT id FROM dg_t WHERE (b = 'b1' OR id = 2) AND c IS NULL;
SELECT u.b, t.id FROM dg_u u JOIN dg_t t ON t.b = u.b;
SELECT u.b, t.id FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b;
SELECT u.b, t.id FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b WHERE t.c = 'c3' OR t.id IS NULL;
SELECT u.b FROM dg_u u WHERE EXISTS (SELECT 1 FROM dg_t t WHERE t.b = u.b);
SELECT t1.id, t2.id FROM dg_t t1 JOIN dg_t t2 ON t1.b = t2.c;
SELECT * FROM dg_t JOIN dg_u USING (b);
-- IN (subquery): rewritten onto the raw column (OPT-4)
SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u);
SELECT id FROM dg_t t WHERE b IN (SELECT u.b FROM dg_u u WHERE u.b <> t.a);
-- NOT over a strict, leakproof operator: rewritten onto the raw column (OPT-4)
SELECT id FROM dg_t WHERE NOT (b <> 'b1');
SELECT id FROM dg_t WHERE id = 5 OR NOT (b <> 'b1');
-- views, FROM sub-queries and inlined CTEs, once pulled up (OPT-5)
SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1';
SELECT id FROM dg_v_invoker WHERE b = 'b1';
WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
SELECT id FROM dg_v_invoker WHERE NOT (b <> 'b1');
SELECT id FROM dg_v_invoker WHERE id = 5 OR NOT (b <> 'b1');
SELECT id FROM dg_v_invoker WHERE b = 'b1' OR c = 'c2';
SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b IN (SELECT b FROM dg_u);
SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.id = 2 OR s.b IN (SELECT b FROM dg_u);
SELECT u.b, v.id FROM dg_u u JOIN dg_v_invoker v ON v.b = u.b;
SELECT u.b, v.id FROM dg_u u LEFT JOIN dg_v_invoker v ON v.b = u.b;
SELECT u.b, v.id FROM dg_u u LEFT JOIN dg_v_invoker v ON v.id = 1 WHERE v.b = 'b1' OR v.id IS NULL;
SELECT t.id, v.id FROM dg_t t JOIN dg_v_invoker v ON t.b = v.b WHERE t.b = 'b1';
-- OPT-4 does not reach these; results still identical
SELECT id FROM dg_t WHERE b IS NULL;
SELECT id FROM dg_t WHERE b <> ALL ('{b1}');
SELECT id FROM dg_t WHERE b <> ALL (SELECT b FROM dg_u);
SELECT id FROM dg_t WHERE coalesce(b, 'z') = 'z';
SELECT id FROM dg_t WHERE b LIKE 'b%';
SELECT id FROM dg_t WHERE (b = 'b2') IS NOT TRUE;
WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
SELECT s.id FROM (SELECT * FROM dg_t LIMIT 100) s WHERE s.b = 'b1';
SELECT s.v FROM (SELECT CASE WHEN k > 0 THEN v END AS v FROM dg_plain) s WHERE s.v = 'b1';
-- the index on the raw column is used; the column condition stays a filter
\c :as_user_seqoff
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b = 'b1';
-- NOT over a strict, leakproof operator: the raw column's index is used (OPT-4)
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE NOT (b <> 'b1');
-- LIKE is not leakproof: no rewrite
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b LIKE 'b1%';
-- pulled-up view, FROM sub-query and CTE: the raw column's index is used (OPT-5)
EXPLAIN (COSTS OFF) SELECT id FROM dg_v_invoker WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1';
EXPLAIN (COSTS OFF) WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT id FROM dg_v_invoker WHERE NOT (b <> 'b1');
-- not pulled up, or not a masking: no rewrite
EXPLAIN (COSTS OFF) WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.id FROM (SELECT * FROM dg_t LIMIT 100) s WHERE s.b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.v FROM (SELECT CASE WHEN k > 0 THEN v END AS v FROM dg_plain) s WHERE s.v = 'b1';
-- IN (subquery): the semijoin condition is on the raw column (OPT-4)
\c :as_user_nloff
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u);
\c :as_user
-- only the operator sees the raw value: other arguments stay masked (OPT-3)
SELECT id FROM dg_t WHERE b = dg_echo(c) ORDER BY id;
-- UPDATE ... WHERE: same rows either way
BEGIN;
UPDATE dg_w SET c2 = 0 WHERE c1 > 0 RETURNING id;
ROLLBACK;
\c :as_su
DROP INDEX dg_t_b_idx;
DROP TABLE dg_plain;
DROP FUNCTION dg_echo(text);

-- New columns: an except list covers them (expanded at use time), an
-- explicit column list does not
CREATE TABLE dg_cov (id int, k int);
INSERT INTO dg_cov VALUES (1, 1), (2, 2);
GRANT SELECT ON dg_cov TO PUBLIC;
CREATE DATA GRANT cov_except AS SELECT (ALL COLUMNS EXCEPT k)
  ON dg_cov WHERE (id > 0) TO dg_user;
CREATE DATA GRANT cov_list AS SELECT (id) ON dg_cov WHERE (id > 0) TO dg_mgr;
ALTER TABLE dg_cov ADD COLUMN note text;
UPDATE dg_cov SET note = 'n' || id;
ALTER TABLE dg_cov SET (data_grants_only = on);
\c :as_user
SELECT * FROM dg_cov ORDER BY id;
\c :as_boss
SELECT * FROM dg_cov ORDER BY id;
\c :as_su
DROP TABLE dg_cov;

-- Filters: an empty keep list hides every column; a Filter alone grants no
-- rows; a Grant and a Filter cannot share a name on one table
CREATE TABLE dg_f2 (id int, a text);
INSERT INTO dg_f2 VALUES (1, 'a1'), (2, 'a2');
GRANT SELECT ON dg_f2 TO PUBLIC;
CREATE DATA GRANT FILTER f2_none AS SELECT () ON dg_f2 TO dg_user;
CREATE DATA GRANT FILTER f2_only AS SELECT ON dg_f2 WHERE (id = 1) TO dg_none;
ALTER TABLE dg_f2 SET (data_grants_only = on);
\c :as_user
SELECT * FROM dg_f2 ORDER BY id;
\c :as_none
SELECT * FROM dg_f2;
\c :as_su
CREATE DATA GRANT f2_none AS SELECT ON dg_f2 TO dg_user;
CREATE DATA GRANT FILTER f2_none AS SELECT ON dg_f2 TO dg_user;
DROP TABLE dg_f2;

-- In a context the table privileges are not checked: the data grants decide.
-- Without a context the privileges are still checked first.
CREATE TABLE dg_priv (id int);
INSERT INTO dg_priv VALUES (1);
CREATE DATA GRANT priv_g AS SELECT (id) ON dg_priv TO dg_user;
ALTER TABLE dg_priv SET (data_grants_only = on);
\c :as_user
SELECT * FROM dg_priv;
\c :as_app
SELECT * FROM dg_priv;
\c :as_su
DROP TABLE dg_priv;

-- In a context the row-level security policies of a governed table do not
-- apply: only the data grants decide
CREATE TABLE dg_rls (id int, k int, v text);
INSERT INTO dg_rls VALUES (1, 1, 'v1'), (2, 1, 'v2'), (3, 2, 'v3');
GRANT SELECT ON dg_rls TO PUBLIC;
CREATE DATA GRANT rls_g AS SELECT (id, v) ON dg_rls WHERE (k > 0) TO dg_user;
ALTER TABLE dg_rls ENABLE ROW LEVEL SECURITY;
CREATE POLICY rls_p ON dg_rls FOR SELECT USING (id <> 2);
ALTER TABLE dg_rls SET (data_grants_only = on);
\c :as_user
SELECT * FROM dg_rls ORDER BY id;
\c :as_su
DROP TABLE dg_rls;

-- A locking read needs only the SELECT data grant; system columns are not
-- masked
CREATE TABLE dg_lk (id int PRIMARY KEY, k int, v text);
INSERT INTO dg_lk VALUES (1, 1, 'v1'), (2, 2, 'v2');
GRANT SELECT, UPDATE, TRUNCATE ON dg_lk TO PUBLIC;
CREATE DATA GRANT lk_g AS SELECT (id, v) ON dg_lk WHERE (k = 1) TO dg_user;
ALTER TABLE dg_lk SET (data_grants_only = on);
\c :as_user
SELECT id, v, ctid IS NOT NULL AS has_ctid FROM dg_lk ORDER BY id FOR UPDATE;
-- TRUNCATE is controlled by the table privilege only
TRUNCATE dg_lk;
SELECT count(*) FROM dg_lk;
\c :as_su
DROP TABLE dg_lk;

-- A BEFORE trigger moving the new row out of the grant is caught by the
-- post-check, and the statement leaves the data unchanged
CREATE TABLE dg_trig (id int, b text);
INSERT INTO dg_trig VALUES (1, 'b1'), (2, 'b2');
GRANT SELECT, UPDATE ON dg_trig TO PUBLIC;
CREATE FUNCTION dg_trig_fn() RETURNS trigger LANGUAGE plpgsql
  AS $$ BEGIN NEW.id := -NEW.id; RETURN NEW; END $$;
CREATE TRIGGER dg_trig_t BEFORE UPDATE ON dg_trig
  FOR EACH ROW EXECUTE FUNCTION dg_trig_fn();
CREATE DATA GRANT trig_g AS SELECT (id, b), UPDATE (b)
  ON dg_trig WHERE (id > 0) TO dg_user;
ALTER TABLE dg_trig SET (data_grants_only = on);
\c :as_user
UPDATE dg_trig SET b = 'bx' WHERE id = 1;
SELECT * FROM dg_trig ORDER BY id;
\c :as_su
DROP TABLE dg_trig;
DROP FUNCTION dg_trig_fn();

-- A nested SELECT in a write sees masked values, not an error: v is
-- partially readable, masked on the row whose predicate does not match
CREATE TABLE dg_src (id int, k int, v text);
CREATE TABLE dg_dst (id int, v text);
INSERT INTO dg_src VALUES (1, 1, 's1'), (2, -1, 's2');
INSERT INTO dg_dst VALUES (1, 'd1'), (2, 'd2');
GRANT SELECT, UPDATE ON dg_src, dg_dst TO PUBLIC;
CREATE DATA GRANT src_all AS SELECT (id) ON dg_src TO dg_user;
CREATE DATA GRANT src_v AS SELECT (id, v) ON dg_src WHERE (k > 0) TO dg_user;
CREATE DATA GRANT dst_g AS SELECT (id, v), UPDATE (v) ON dg_dst TO dg_user;
ALTER TABLE dg_src SET (data_grants_only = on);
ALTER TABLE dg_dst SET (data_grants_only = on);
-- A nested SELECT in a write sees masked values (NULL, no error) ...
\c :as_user
UPDATE dg_dst d SET v = (SELECT s.v FROM dg_src s WHERE s.id = d.id);
SELECT * FROM dg_dst ORDER BY id;
-- ... while a direct reference to the masked cell is an error
UPDATE dg_dst d SET v = s.v FROM dg_src s WHERE d.id = s.id;
\c :as_su
DROP TABLE dg_src, dg_dst;

-- is_column_authorized in RETURNING sees the new row: after the update the
-- row no longer matches the SELECT predicate, so note is not readable
CREATE TABLE dg_ret (id int, status text, note text);
INSERT INTO dg_ret VALUES (1, 'open', 'n1');
GRANT SELECT, UPDATE ON dg_ret TO PUBLIC;
CREATE DATA GRANT ret_sel AS SELECT ON dg_ret WHERE (status = 'open') TO dg_user;
CREATE DATA GRANT ret_upd AS UPDATE (status) ON dg_ret TO dg_user;
ALTER TABLE dg_ret SET (data_grants_only = on);
\c :as_user
UPDATE dg_ret SET status = 'closed' WHERE id = 1 RETURNING is_column_authorized(note);
\c :as_su
DROP TABLE dg_ret;

-- A whole-row reference in a write counts as referencing every column
\c :as_user
UPDATE dg_w SET c2 = 0 WHERE dg_w IS NOT NULL;
\c :as_su

-- In a context, function bodies are judged by the context too, whatever the
-- function's owner (here a superuser) and its SECURITY DEFINER setting
CREATE TABLE dg_fn (id int, k int);
INSERT INTO dg_fn VALUES (1, 1), (2, -1);
GRANT SELECT ON dg_fn TO PUBLIC;
CREATE DATA GRANT fn_g AS SELECT (id, k) ON dg_fn WHERE (k > 0) TO dg_user;
ALTER TABLE dg_fn SET (data_grants_only = on);
CREATE FUNCTION dg_fn_def() RETURNS bigint LANGUAGE sql SECURITY DEFINER
  AS 'SELECT count(*) FROM dg_fn';
CREATE FUNCTION dg_fn_inv() RETURNS bigint LANGUAGE sql
  AS 'SELECT count(*) FROM dg_fn';
\c :as_user
SELECT count(*) FROM dg_fn;
SELECT dg_fn_def();
SELECT dg_fn_inv();
\c :as_su
DROP TABLE dg_fn;
DROP FUNCTION dg_fn_def(), dg_fn_inv();

-- Grants are tracked in pg_depend: dropping a column of the predicate or of
-- a column list, or a function of the predicate, is blocked unless it
-- cascades to the whole grant
CREATE TABLE dg_dep (id int, k int, note text, ssn text);
INSERT INTO dg_dep VALUES (1, 1, 'n1', 's1');
GRANT SELECT ON dg_dep TO PUBLIC;
CREATE FUNCTION dg_dep_fn(int) RETURNS bool IMMUTABLE LANGUAGE sql
  AS 'SELECT $1 > 0';
CREATE DATA ROLE dg_dep;
CREATE DATA GRANT dep_g
  AS SELECT (id, note), UPDATE (note) ON dg_dep WHERE (k > 0)
  TO dg_user;
CREATE DATA GRANT dep_h
  AS SELECT (id, ssn) ON dg_dep WHERE (dg_dep_fn(k))
  TO dg_user;
CREATE DATA GRANT FILTER dep_f AS SELECT (id, k)
  ON dg_dep WHERE (note IS NOT NULL) TO dg_user;
CREATE DATA GRANT dep_d AS SELECT (id) ON dg_dep TO dg_dep;
ALTER TABLE dg_dep SET (data_grants_only = on);
ALTER TABLE dg_dep DROP COLUMN k;
ALTER TABLE dg_dep DROP COLUMN note;
ALTER TABLE dg_dep DROP COLUMN ssn;
-- only the predicate is re-analyzed on a type change
ALTER TABLE dg_dep ALTER COLUMN k TYPE bigint;
ALTER TABLE dg_dep ALTER COLUMN id TYPE bigint;
DROP FUNCTION dg_dep_fn(int);
-- renaming is harmless: the column lists and predicates use column numbers
ALTER TABLE dg_dep RENAME COLUMN k TO kk;
-- the grants are still in place
\c :as_user
SELECT * FROM dg_dep;
\c :as_su
SELECT pg_describe_object('pg_datagrant'::regclass, oid, 0) FROM pg_datagrant
 WHERE dgrelid = 'dg_dep'::regclass ORDER BY 1;
-- DROP DATA ROLE is blocked while the role holds a grant
DROP DATA ROLE dg_dep;
DROP DATA GRANT dep_d ON dg_dep;
DROP DATA ROLE dg_dep;
SELECT dgname FROM pg_datagrant WHERE dgrelid = 'dg_dep'::regclass ORDER BY 1;
-- CASCADE drops the whole grant, with all its operations
CREATE DATA GRANT dep_c
  AS SELECT, UPDATE ON dg_dep WHERE (kk > 0) TO dg_mgr;
ALTER TABLE dg_dep DROP COLUMN kk CASCADE;
SELECT count(*) FROM pg_datagrant WHERE dgrelid = 'dg_dep'::regclass;
DROP TABLE dg_dep;

-- Grants go away with their table
DROP VIEW dg_v_owner, dg_v_invoker;
DROP TABLE dg_t, dg_s, dg_u, dg_emp, dg_w;
SELECT count(*) FROM pg_datagrant;

DROP FUNCTION dg_leak(text);
DROP DATA ROLE dg_user;
DROP DATA ROLE dg_mgr;
DROP DATA ROLE dg_none;
SELECT pg_drop_trusted_issuer('https://regress.example.com');
