--
-- DATA ROLE
-- Identity primitives: data roles are independent objects.
--

-- A data role and a database role may share a name without either affecting
-- the other.
CREATE ROLE regress_id_role;
CREATE DATA ROLE regress_id_role;
SELECT drname FROM pg_data_roles WHERE drname = 'regress_id_role';
SELECT rolname FROM pg_roles WHERE rolname = 'regress_id_role';

-- Names are unique within the data role naming space.
CREATE DATA ROLE regress_id_role;

-- A data role that has no database role of the same name is not a login
-- principal and cannot be granted or own objects.
CREATE DATA ROLE regress_id_only;
SELECT count(*) FROM pg_roles WHERE rolname = 'regress_id_only';
SET ROLE regress_id_only;
RESET ROLE;
GRANT regress_id_only TO regress_id_role;
CREATE TABLE id_owner_test (a int);
ALTER TABLE id_owner_test OWNER TO regress_id_only;
DROP TABLE id_owner_test;

-- The view is readable by every user.
CREATE ROLE regress_id_reader;
SET ROLE regress_id_reader;
SELECT count(*) FROM pg_data_roles WHERE drname LIKE 'regress_id%';
RESET ROLE;

-- Creating and dropping data roles requires a superuser.
SET ROLE regress_id_reader;
CREATE DATA ROLE regress_id_nope;
DROP DATA ROLE regress_id_role;
RESET ROLE;

-- DROP DATA ROLE errors on a missing name unless IF EXISTS is given.
DROP DATA ROLE regress_id_only;
SELECT count(*) FROM pg_data_roles WHERE drname LIKE 'regress_id%';
DROP DATA ROLE regress_id_only;
DROP DATA ROLE IF EXISTS regress_id_only;

-- There is no statement that creates an end user as a database object.
CREATE END USER wang;

-- Clean up.
DROP DATA ROLE regress_id_role;
DROP ROLE regress_id_reader;
DROP ROLE regress_id_role;
