--
-- DATAGRANT
-- Cell-level access control: data grants (rows x columns rectangles,
-- combined with OR) and data filters (combined with AND).
--

CREATE ROLE regress_dg_user;
CREATE ROLE regress_dg_mgr;
CREATE ROLE regress_dg_boss IN ROLE regress_dg_mgr;
CREATE ROLE regress_dg_none;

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
CREATE DATA GRANT g1 AS SELECT (id, a, b) ON dg_t WHERE (x > 0) TO regress_dg_user;
CREATE DATA GRANT g2 AS SELECT (id, a, c) ON dg_t WHERE (y > 0) TO regress_dg_user;
-- A manager role sees everything (the default privilege list is SELECT)
CREATE DATA GRANT g_mgr AS SELECT ON dg_t TO regress_dg_mgr;

SELECT dgname, dgkind, dgcmd, dgrole::regrole, dgexcept, dgcols
  FROM pg_datagrant WHERE dgrelid = 'dg_t'::regclass ORDER BY dgname, dgcmd;

-- Not enforced until data_grants_only is set
SET ROLE regress_dg_user;
SELECT count(*) FROM dg_t;
RESET ROLE;
ALTER TABLE dg_t SET (data_grants_only = on);

-- The owner (and superusers) are exempt
SELECT * FROM dg_t ORDER BY id;

-- The union of the two rectangles, projected column by column:
-- x, y are covered by no grant (NULL); id, a by both (visible on all rows);
-- b only where x > 0, c only where y > 0; row 4 matches neither grant.
SET ROLE regress_dg_user;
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
RESET ROLE;

-- Views: a default view runs with its owner's rights (here exempt),
-- a security_invoker view with the caller's
CREATE VIEW dg_v_owner AS SELECT id, b, c FROM dg_t;
CREATE VIEW dg_v_invoker WITH (security_invoker) AS SELECT id, b, c FROM dg_t;
GRANT SELECT ON dg_v_owner, dg_v_invoker TO PUBLIC;
SET ROLE regress_dg_user;
SELECT * FROM dg_v_owner ORDER BY id;
SELECT * FROM dg_v_invoker ORDER BY id;
-- is_column_authorized only accepts direct table columns (not view columns)
SELECT is_column_authorized(c) FROM dg_v_invoker;
RESET ROLE;

-- Role membership: regress_dg_boss inherits g_mgr
SET ROLE regress_dg_boss;
SELECT * FROM dg_t ORDER BY id;
-- No grant at all: no rows
SET ROLE regress_dg_none;
SELECT count(*) FROM dg_t;
RESET ROLE;

-- Filters narrow rows and keep only the listed columns
CREATE DATA GRANT FILTER f1 AS SELECT (id, a, c) ON dg_t WHERE (id <> 3) TO regress_dg_user;
SET ROLE regress_dg_user;
SELECT * FROM dg_t ORDER BY id;
RESET ROLE;
DROP DATA GRANT f1 ON dg_t;

-- Cached plans follow the current role and grant changes
PREPARE q AS SELECT id, b, c FROM dg_t ORDER BY id;
EXECUTE q;
SET ROLE regress_dg_user;
EXECUTE q;
RESET ROLE;
DROP DATA GRANT g2 ON dg_t;
SET ROLE regress_dg_user;
EXECUTE q;
RESET ROLE;
EXECUTE q;
DEALLOCATE q;
CREATE DATA GRANT g2 AS SELECT (id, a, c) ON dg_t WHERE (y > 0) TO regress_dg_user;

-- Implication: G3 = {id,v} x (k > 0), G4 = {id,w} x (k > 10).
-- v needs no masking because k > 10 implies k > 0; w does.
CREATE TABLE dg_s (id int, k int, v text, w text);
INSERT INTO dg_s VALUES (1, 5, 'v1', 'w1'), (2, 20, 'v2', 'w2'), (3, -1, 'v3', 'w3');
GRANT SELECT ON dg_s TO PUBLIC;
ALTER TABLE dg_s SET (data_grants_only = on);
CREATE DATA GRANT g3 AS SELECT (id, v) ON dg_s WHERE (k > 0) TO regress_dg_user;
CREATE DATA GRANT g4 AS SELECT (id, w) ON dg_s WHERE (k > 10) TO regress_dg_user;
-- "All columns except k"
CREATE DATA GRANT g5 AS SELECT (ALL COLUMNS EXCEPT k) ON dg_s TO regress_dg_mgr;
SET ROLE regress_dg_user;
EXPLAIN (VERBOSE, COSTS OFF) SELECT * FROM dg_s;
SELECT * FROM dg_s ORDER BY id;
SET ROLE regress_dg_boss;
SELECT * FROM dg_s ORDER BY id;
RESET ROLE;

-- Data modification without any grant for the operation is an error
SET ROLE regress_dg_user;
UPDATE dg_t SET a = 'z';
DELETE FROM dg_t;
INSERT INTO dg_t VALUES (9, 1, 1, 'a9', 'b9', 'c9');
COPY dg_t FROM stdin;
\.
-- Reading protected tables as a source writes masked values
INSERT INTO dg_u SELECT b FROM dg_t WHERE id IN (1, 2);
SELECT * FROM dg_u ORDER BY b NULLS FIRST;
CREATE TEMP TABLE dg_copy AS SELECT * FROM dg_t;
SELECT * FROM dg_copy ORDER BY id;
COPY dg_t TO stdout;
COPY dg_t (id, c) TO stdout;
RESET ROLE;

-- Registration checks
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > (SELECT 0)) TO public;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > random()) TO public;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (count(*) > 0) TO public;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (x > 0) garbage TO public;
CREATE DATA GRANT bad AS SELECT ON dg_t WHERE (nope > 0) TO public;
CREATE DATA GRANT bad AS SELECT (nope) ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT (ctid) ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT ON dg_v_owner TO public;
-- privilege lists
CREATE DATA GRANT bad AS SELECT, select ON dg_t TO public;
CREATE DATA GRANT bad AS DELETE (a) ON dg_t TO public;
CREATE DATA GRANT bad AS TRUNCATE ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT a ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT (a,) ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT (ALL COLUMNS a) ON dg_t TO public;
CREATE DATA GRANT bad AS SELECT UPDATE ON dg_t TO public;
CREATE DATA GRANT g1 AS SELECT ON dg_t TO public;
DROP DATA GRANT nope ON dg_t;
SET ROLE regress_dg_user;
CREATE DATA GRANT bad AS SELECT ON dg_t TO public;
RESET ROLE;

-- Multiple grantees, OR REPLACE and the catalog view
CREATE ROLE regress_dg_multi;
CREATE DATA GRANT multi AS SELECT (id, v) ON dg_s WHERE (k > 0)
  TO regress_dg_user, regress_dg_multi;
SET ROLE regress_dg_user;
SELECT id, v FROM dg_s ORDER BY id;
RESET ROLE;
SET ROLE regress_dg_multi;
SELECT id, v FROM dg_s ORDER BY id;
RESET ROLE;
SELECT grantname, kind, grantee, cmd, cols, excluded, predicate
  FROM pg_data_grants WHERE tablename = 'dg_s' ORDER BY 1, 3, 4;
CREATE OR REPLACE DATA GRANT multi AS SELECT (id, w) ON dg_s WHERE (k > 10)
  TO regress_dg_multi;
SELECT grantname, grantee, cmd, cols, excluded, predicate
  FROM pg_data_grants WHERE grantname = 'multi' ORDER BY 1, 2;
DROP DATA GRANT multi ON dg_s;
DROP DATA GRANT IF EXISTS multi ON dg_s;
DROP ROLE regress_dg_multi;

--
-- Write path
--
-- Row-level example: G = SELECT (id, owner, phone) + UPDATE (phone, owner)
-- on the rows where owner = current user.
CREATE TABLE dg_emp (id int, owner name, phone text, salary int);
INSERT INTO dg_emp VALUES (1, 'regress_dg_user', 'p1', 100),
                          (2, 'regress_dg_boss', 'p2', 200);
GRANT SELECT, INSERT, UPDATE, DELETE ON dg_emp TO PUBLIC;
ALTER TABLE dg_emp SET (data_grants_only = on);
CREATE DATA GRANT own
  AS SELECT (id, owner, phone), UPDATE (phone, owner)
  ON dg_emp WHERE (owner = current_user) TO public;
SELECT dgname, dgcmd, dgcols FROM pg_datagrant
  WHERE dgrelid = 'dg_emp'::regclass ORDER BY dgcmd;
SET ROLE regress_dg_user;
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
RESET ROLE;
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
  ON dg_w WHERE (c1 > 10) TO regress_dg_user;
CREATE DATA GRANT g2
  AS SELECT (id, c2), UPDATE (id, c2), INSERT (id, k, c2), DELETE
  ON dg_w WHERE (k = 1) TO regress_dg_user;
SET ROLE regress_dg_user;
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
RESET ROLE;
SELECT * FROM dg_w ORDER BY id;

-- RETURNING hides a row that is no longer readable after the update, even
-- when no column is masked
CREATE TABLE dg_r (id int, status text, note text);
INSERT INTO dg_r VALUES (1, 'open', 'n1');
GRANT SELECT, UPDATE ON dg_r TO PUBLIC;
ALTER TABLE dg_r SET (data_grants_only = on);
CREATE DATA GRANT gs AS SELECT ON dg_r WHERE (status = 'open') TO regress_dg_user;
CREATE DATA GRANT gu AS UPDATE (status) ON dg_r TO regress_dg_user;
SET ROLE regress_dg_user;
BEGIN;
UPDATE dg_r SET status = 'closed' RETURNING *;
ROLLBACK;
RESET ROLE;
DROP TABLE dg_r;

-- Filters only apply to SELECT (as in Oracle).  They narrow UPDATE and
-- DELETE indirectly, since only readable rows can be modified, but neither
-- the columns they drop nor their row condition restrict what is written.
CREATE TABLE dg_f (id int, region text, note text, memo text);
INSERT INTO dg_f VALUES (1, 'east', 'n1', 'm1'), (2, 'west', 'n2', 'm2');
GRANT SELECT, INSERT, UPDATE ON dg_f TO PUBLIC;
ALTER TABLE dg_f SET (data_grants_only = on);
CREATE DATA GRANT g AS SELECT, INSERT, UPDATE ON dg_f TO regress_dg_user;
CREATE DATA GRANT FILTER f AS SELECT (id, region, note)
  ON dg_f WHERE (region = 'east') TO regress_dg_user;
SET ROLE regress_dg_user;
SELECT * FROM dg_f ORDER BY id;
BEGIN;
-- memo is writable though not readable; row 2 is not readable: skipped
UPDATE dg_f SET memo = 'x' RETURNING *;
-- moving a row out of the filter, or inserting outside it, is allowed
UPDATE dg_f SET region = 'west' WHERE id = 1 RETURNING *;
INSERT INTO dg_f VALUES (3, 'west', 'n3', 'm3') RETURNING *;
SELECT * FROM dg_f ORDER BY id;
ROLLBACK;
RESET ROLE;
DROP TABLE dg_f;

-- Updates through a security_invoker view are checked like direct ones
CREATE VIEW dg_wv WITH (security_invoker) AS SELECT * FROM dg_w;
GRANT SELECT, UPDATE ON dg_wv TO PUBLIC;
SET ROLE regress_dg_user;
BEGIN;
UPDATE dg_wv SET c2 = 0 RETURNING *;
ROLLBACK;
UPDATE dg_wv SET c2 = c1;
RESET ROLE;
DROP VIEW dg_wv;

--
-- Optimization (OPT): strict, leakproof conditions on partially readable
-- columns are rewritten onto the raw column, so indexes can be used.
-- Results must be identical with the optimization on and off (OPT-1).
--
CREATE FUNCTION dg_same(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  on_res text;
  off_res text;
  sql text := format('SELECT string_agg(x::text, %L ORDER BY x::text) FROM (%s) x', ' | ', q);
BEGIN
  PERFORM set_config('datagrant_unmask_quals', 'on', true);
  EXECUTE sql INTO on_res;
  PERFORM set_config('datagrant_unmask_quals', 'off', true);
  EXECUTE sql INTO off_res;
  PERFORM set_config('datagrant_unmask_quals', 'on', true);
  IF on_res IS NOT DISTINCT FROM off_res THEN
    RETURN 'same: ' || coalesce(on_res, '<no rows>');
  END IF;
  RETURN 'DIFFERENT: on=' || coalesce(on_res, '<no rows>') || ' off=' || coalesce(off_res, '<no rows>');
END $$;
CREATE FUNCTION dg_echo(text) RETURNS text LANGUAGE plpgsql COST 0.0000001
  AS $$ BEGIN RAISE NOTICE 'echo saw %', $1; RETURN $1; END $$;
CREATE INDEX dg_t_b_idx ON dg_t (b);
-- a table without data grants, for a user-written CASE of the masking shape
CREATE TABLE dg_plain (k int, v text);
INSERT INTO dg_plain VALUES (1, 'b1'), (-1, 'b1'), (NULL, 'b1');
CREATE INDEX dg_plain_v_idx ON dg_plain (v);
GRANT SELECT ON dg_plain TO PUBLIC;
SET ROLE regress_dg_user;
-- covered: comparisons, IN, AND/OR nesting, joins, outer references
SELECT dg_same($$SELECT id FROM dg_t WHERE b = 'b1'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b = 'b2'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b <> 'b1'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b IN ('b1', 'b2', 'b3')$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b > 'b1' OR c = 'c2'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE (b = 'b1' OR id = 2) AND c IS NULL$$);
SELECT dg_same($$SELECT u.b, t.id FROM dg_u u JOIN dg_t t ON t.b = u.b$$);
SELECT dg_same($$SELECT u.b, t.id FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b$$);
SELECT dg_same($$SELECT u.b, t.id FROM dg_u u LEFT JOIN dg_t t ON t.b = u.b WHERE t.c = 'c3' OR t.id IS NULL$$);
SELECT dg_same($$SELECT u.b FROM dg_u u WHERE EXISTS (SELECT 1 FROM dg_t t WHERE t.b = u.b)$$);
SELECT dg_same($$SELECT t1.id, t2.id FROM dg_t t1 JOIN dg_t t2 ON t1.b = t2.c$$);
SELECT dg_same($$SELECT * FROM dg_t JOIN dg_u USING (b)$$);
-- IN (subquery): rewritten onto the raw column (OPT-4)
SELECT dg_same($$SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u)$$);
SELECT dg_same($$SELECT id FROM dg_t t WHERE b IN (SELECT u.b FROM dg_u u WHERE u.b <> t.a)$$);
-- NOT over a strict, leakproof operator: rewritten onto the raw column (OPT-4)
SELECT dg_same($$SELECT id FROM dg_t WHERE NOT (b <> 'b1')$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE id = 5 OR NOT (b <> 'b1')$$);
-- views, FROM sub-queries and inlined CTEs, once pulled up (OPT-5)
SELECT dg_same($$SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1'$$);
SELECT dg_same($$SELECT id FROM dg_v_invoker WHERE b = 'b1'$$);
SELECT dg_same($$WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'$$);
SELECT dg_same($$SELECT id FROM dg_v_invoker WHERE NOT (b <> 'b1')$$);
SELECT dg_same($$SELECT id FROM dg_v_invoker WHERE id = 5 OR NOT (b <> 'b1')$$);
SELECT dg_same($$SELECT id FROM dg_v_invoker WHERE b = 'b1' OR c = 'c2'$$);
SELECT dg_same($$SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b IN (SELECT b FROM dg_u)$$);
SELECT dg_same($$SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.id = 2 OR s.b IN (SELECT b FROM dg_u)$$);
SELECT dg_same($$SELECT u.b, v.id FROM dg_u u JOIN dg_v_invoker v ON v.b = u.b$$);
SELECT dg_same($$SELECT u.b, v.id FROM dg_u u LEFT JOIN dg_v_invoker v ON v.b = u.b$$);
SELECT dg_same($$SELECT u.b, v.id FROM dg_u u LEFT JOIN dg_v_invoker v ON v.id = 1 WHERE v.b = 'b1' OR v.id IS NULL$$);
SELECT dg_same($$SELECT t.id, v.id FROM dg_t t JOIN dg_v_invoker v ON t.b = v.b WHERE t.b = 'b1'$$);
-- OPT-4 does not reach these; results still identical
SELECT dg_same($$SELECT id FROM dg_t WHERE b IS NULL$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b <> ALL ('{b1}')$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b <> ALL (SELECT b FROM dg_u)$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE coalesce(b, 'z') = 'z'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE b LIKE 'b%'$$);
SELECT dg_same($$SELECT id FROM dg_t WHERE (b = 'b2') IS NOT TRUE$$);
SELECT dg_same($$WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1'$$);
SELECT dg_same($$SELECT s.id FROM (SELECT * FROM dg_t LIMIT 100) s WHERE s.b = 'b1'$$);
SELECT dg_same($$SELECT s.v FROM (SELECT CASE WHEN k > 0 THEN v END AS v FROM dg_plain) s WHERE s.v = 'b1'$$);
-- the index on the raw column is used; the column condition stays a filter
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b = 'b1';
SET datagrant_unmask_quals = off;
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b = 'b1';
SET datagrant_unmask_quals = on;
-- NOT over a strict, leakproof operator: the raw column's index is used (OPT-4)
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE NOT (b <> 'b1');
-- LIKE is not leakproof: no rewrite
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b LIKE 'b1%';
-- pulled-up view, FROM sub-query and CTE: the raw column's index is used (OPT-5)
EXPLAIN (COSTS OFF) SELECT id FROM dg_v_invoker WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b = 'b1';
EXPLAIN (COSTS OFF) WITH s AS (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT id FROM dg_v_invoker WHERE NOT (b <> 'b1');
SET datagrant_unmask_quals = off;
EXPLAIN (COSTS OFF) SELECT id FROM dg_v_invoker WHERE b = 'b1';
SET datagrant_unmask_quals = on;
-- not pulled up, or not a masking: no rewrite
EXPLAIN (COSTS OFF) WITH s AS MATERIALIZED (SELECT * FROM dg_t) SELECT id FROM s WHERE b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.id FROM (SELECT * FROM dg_t LIMIT 100) s WHERE s.b = 'b1';
EXPLAIN (COSTS OFF) SELECT s.v FROM (SELECT CASE WHEN k > 0 THEN v END AS v FROM dg_plain) s WHERE s.v = 'b1';
RESET enable_seqscan;
-- IN (subquery): the semijoin condition is on the raw column (OPT-4)
SET enable_nestloop = off;
EXPLAIN (COSTS OFF) SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u);
RESET enable_nestloop;
-- only the operator sees the raw value: other arguments stay masked (OPT-3)
SELECT id FROM dg_t WHERE b = dg_echo(c) ORDER BY id;
-- UPDATE ... WHERE: same rows either way
BEGIN;
UPDATE dg_w SET c2 = 0 WHERE c1 > 0 RETURNING id;
ROLLBACK;
SET datagrant_unmask_quals = off;
BEGIN;
UPDATE dg_w SET c2 = 0 WHERE c1 > 0 RETURNING id;
ROLLBACK;
RESET datagrant_unmask_quals;
RESET ROLE;
DROP INDEX dg_t_b_idx;
DROP TABLE dg_plain;
DROP FUNCTION dg_same(text), dg_echo(text);

-- Grants are tracked in pg_depend and pg_shdepend: dropping a column of the
-- predicate or of a column list, or a function of the predicate, is blocked
-- unless it cascades to the whole grant
CREATE TABLE dg_dep (id int, k int, note text, ssn text);
INSERT INTO dg_dep VALUES (1, 1, 'n1', 's1');
GRANT SELECT ON dg_dep TO PUBLIC;
CREATE FUNCTION dg_dep_fn(int) RETURNS bool IMMUTABLE LANGUAGE sql
  AS 'SELECT $1 > 0';
CREATE ROLE regress_dg_dep;
CREATE DATA GRANT dep_g
  AS SELECT (id, note), UPDATE (note) ON dg_dep WHERE (k > 0)
  TO regress_dg_user;
CREATE DATA GRANT dep_h
  AS SELECT (id, ssn) ON dg_dep WHERE (dg_dep_fn(k))
  TO regress_dg_user;
CREATE DATA GRANT FILTER dep_f AS SELECT (id, k)
  ON dg_dep WHERE (note IS NOT NULL) TO regress_dg_user;
CREATE DATA GRANT dep_d AS SELECT (id) ON dg_dep TO regress_dg_dep;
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
SET ROLE regress_dg_user;
SELECT * FROM dg_dep;
RESET ROLE;
SELECT pg_describe_object('pg_datagrant'::regclass, oid, 0) FROM pg_datagrant
 WHERE dgrelid = 'dg_dep'::regclass ORDER BY 1;
-- DROP ROLE is blocked while the role holds a grant
DROP ROLE regress_dg_dep;
-- DROP OWNED removes the grants of one role only
DROP OWNED BY regress_dg_dep;
DROP ROLE regress_dg_dep;
SELECT dgname FROM pg_datagrant WHERE dgrelid = 'dg_dep'::regclass ORDER BY 1;
-- CASCADE drops the whole grant, with all its operations
CREATE DATA GRANT dep_c
  AS SELECT, UPDATE ON dg_dep WHERE (kk > 0) TO regress_dg_mgr;
ALTER TABLE dg_dep DROP COLUMN kk CASCADE;
SELECT count(*) FROM pg_datagrant WHERE dgrelid = 'dg_dep'::regclass;
DROP TABLE dg_dep;

-- Grants go away with their table
DROP TABLE dg_copy;
DROP VIEW dg_v_owner, dg_v_invoker;
DROP TABLE dg_t, dg_s, dg_u, dg_emp, dg_w;
SELECT count(*) FROM pg_datagrant;

DROP FUNCTION dg_leak(text);
DROP ROLE regress_dg_user, regress_dg_boss, regress_dg_mgr, regress_dg_none;
