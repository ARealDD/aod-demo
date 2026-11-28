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
SELECT pg_create_data_grant('g1', 'dg_t', 'regress_dg_user', '{id,a,b}', 'x > 0') > 0 AS ok;
SELECT pg_create_data_grant('g2', 'dg_t', 'regress_dg_user', '{id,a,c}', 'y > 0') > 0 AS ok;
-- A manager role sees everything
SELECT pg_create_data_grant('g_mgr', 'dg_t', 'regress_dg_mgr') > 0 AS ok;

SELECT dgname, dgkind, dgrole::regrole, dgexcept, dgcols
  FROM pg_datagrant WHERE dgrelid = 'dg_t'::regclass ORDER BY dgname;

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
SELECT pg_create_data_filter('f1', 'dg_t', 'regress_dg_user', '{id,a,c}', 'id <> 3') > 0 AS ok;
SET ROLE regress_dg_user;
SELECT * FROM dg_t ORDER BY id;
RESET ROLE;
SELECT pg_drop_data_grant('f1', 'dg_t');

-- Cached plans follow the current role and grant changes
PREPARE q AS SELECT id, b, c FROM dg_t ORDER BY id;
EXECUTE q;
SET ROLE regress_dg_user;
EXECUTE q;
RESET ROLE;
SELECT pg_drop_data_grant('g2', 'dg_t');
SET ROLE regress_dg_user;
EXECUTE q;
RESET ROLE;
EXECUTE q;
DEALLOCATE q;
SELECT pg_create_data_grant('g2', 'dg_t', 'regress_dg_user', '{id,a,c}', 'y > 0') > 0 AS ok;

-- Implication: G3 = {id,v} x (k > 0), G4 = {id,w} x (k > 10).
-- v needs no masking because k > 10 implies k > 0; w does.
CREATE TABLE dg_s (id int, k int, v text, w text);
INSERT INTO dg_s VALUES (1, 5, 'v1', 'w1'), (2, 20, 'v2', 'w2'), (3, -1, 'v3', 'w3');
GRANT SELECT ON dg_s TO PUBLIC;
ALTER TABLE dg_s SET (data_grants_only = on);
SELECT pg_create_data_grant('g3', 'dg_s', 'regress_dg_user', '{id,v}', 'k > 0') > 0 AS ok;
SELECT pg_create_data_grant('g4', 'dg_s', 'regress_dg_user', '{id,w}', 'k > 10') > 0 AS ok;
-- "All columns except k"
SELECT pg_create_data_grant('g5', 'dg_s', 'regress_dg_mgr', '{k}', NULL, true) > 0 AS ok;
SET ROLE regress_dg_user;
EXPLAIN (VERBOSE, COSTS OFF) SELECT * FROM dg_s;
SELECT * FROM dg_s ORDER BY id;
SET ROLE regress_dg_boss;
SELECT * FROM dg_s ORDER BY id;
RESET ROLE;

-- Data modification on protected tables is not supported (yet) ...
SET ROLE regress_dg_user;
UPDATE dg_t SET a = 'z';
DELETE FROM dg_t;
INSERT INTO dg_t VALUES (9, 1, 1, 'a9', 'b9', 'c9');
COPY dg_t FROM stdin;
\.
-- ... but reading them as a source is, with masked values
INSERT INTO dg_u SELECT b FROM dg_t WHERE id IN (1, 2);
SELECT * FROM dg_u ORDER BY b NULLS FIRST;
CREATE TEMP TABLE dg_copy AS SELECT * FROM dg_t;
SELECT * FROM dg_copy ORDER BY id;
COPY dg_t TO stdout;
COPY dg_t (id, c) TO stdout;
RESET ROLE;

-- Registration checks
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'x > (SELECT 0)');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'x > random()');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'count(*) > 0');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'x > 0; DROP TABLE dg_t');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'x > 0 FROM dg_u');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, 'nope > 0');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', '{nope}');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', '{ctid}');
SELECT pg_create_data_grant('bad', 'dg_v_owner', 'public');
SELECT pg_create_data_grant('bad', 'dg_t', 'public', NULL, NULL, true);
SELECT pg_create_data_grant('g1', 'dg_t', 'public');
SELECT pg_drop_data_grant('nope', 'dg_t');
SET ROLE regress_dg_user;
SELECT pg_create_data_grant('bad', 'dg_t', 'public');
RESET ROLE;

-- Grants are not tracked in pg_depend: a predicate on a dropped column
-- fails when used
ALTER TABLE dg_s DROP COLUMN k;
SET ROLE regress_dg_user;
SELECT * FROM dg_s;
RESET ROLE;

-- Grants go away with their table
DROP TABLE dg_copy;
DROP VIEW dg_v_owner, dg_v_invoker;
DROP TABLE dg_t, dg_s, dg_u;
SELECT count(*) FROM pg_datagrant;

DROP FUNCTION dg_leak(text);
DROP ROLE regress_dg_user, regress_dg_boss, regress_dg_mgr, regress_dg_none;
