--
-- TRUSTED ISSUER
-- Registration, modification and removal of trusted issuers.
--

-- Register and view.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub', 'department', 'region']);
SELECT iss, jwks_uri, aud, role_claim, user_claim,
       included_claims, max_token_lifetime
  FROM pg_trusted_issuers;

-- The user identity claim must be part of the claim list.
SELECT pg_create_trusted_issuer('https://idp2.example.com',
       'https://idp2.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['department', 'region']);
SELECT count(*) FROM pg_trusted_issuers;

-- iss is unique.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub']);

-- Update and remove.
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region']);
SELECT iss, jwks_uri, aud, included_claims, max_token_lifetime
  FROM pg_trusted_issuers;

-- Only superusers may manage the list.
CREATE ROLE regress_ti_reader;
SET ROLE regress_ti_reader;
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_create_trusted_issuer('https://idp3.example.com',
       'https://idp3.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub']);
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region']);
SELECT pg_drop_trusted_issuer('https://idp.example.com');
RESET ROLE;
SELECT count(*) FROM pg_trusted_issuers;
DROP ROLE regress_ti_reader;

SELECT pg_drop_trusted_issuer('https://idp.example.com');
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_drop_trusted_issuer('https://idp.example.com');
