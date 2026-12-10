--
-- TRUSTED ISSUER
-- Registration, modification and removal of trusted issuers.
--

-- Register and view.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub', 'department', 'region'], NULL);
SELECT iss, jwks_uri, aud, role_claim, user_claim,
       included_claims, max_token_lifetime
  FROM pg_trusted_issuers;

-- The user identity claim must be part of the claim list.
SELECT pg_create_trusted_issuer('https://idp2.example.com',
       'https://idp2.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['department', 'region'], NULL);
SELECT count(*) FROM pg_trusted_issuers;

-- iss is unique.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL);

-- The application claim is optional.
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub', 'region'], 'azp');
SELECT iss, app_claim FROM pg_trusted_issuers;

-- Update and remove.
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region'], NULL);
SELECT iss, jwks_uri, aud, included_claims, app_claim, max_token_lifetime
  FROM pg_trusted_issuers;

-- Only superusers may manage the list.
CREATE ROLE regress_ti_reader;
SET ROLE regress_ti_reader;
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_create_trusted_issuer('https://idp3.example.com',
       'https://idp3.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL);
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       'https://idp.example.com/jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region'], NULL);
SELECT pg_drop_trusted_issuer('https://idp.example.com');
RESET ROLE;
SELECT count(*) FROM pg_trusted_issuers;
DROP ROLE regress_ti_reader;

SELECT pg_drop_trusted_issuer('https://idp.example.com');
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_drop_trusted_issuer('https://idp.example.com');
