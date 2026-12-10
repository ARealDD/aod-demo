--
-- TRUSTED ISSUER
-- Registration, modification and removal of trusted issuers.
--

-- The public key set is a local file; http(s) is left to an external
-- refresher.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       '/tmp/idp.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub', 'department', 'region'], NULL, 300, true, true);
SELECT iss, jwks_uri, aud, role_claim, user_claim,
       included_claims, max_token_lifetime, jwks_ttl,
       enforce_exp, enforce_aud
  FROM pg_trusted_issuers;

-- An http(s) address is refused.
SELECT pg_create_trusted_issuer('https://idp2.example.com',
       'https://idp2.example.com/jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL, 300, true, true);

-- jwks_ttl must not be negative.
SELECT pg_create_trusted_issuer('https://idp2.example.com',
       '/tmp/idp2.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL, -1, true, true);

-- The user identity claim must be part of the claim list.
SELECT pg_create_trusted_issuer('https://idp2.example.com',
       '/tmp/idp2.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['department', 'region'], NULL, 300, true, true);
SELECT count(*) FROM pg_trusted_issuers;

-- iss is unique.
SELECT pg_create_trusted_issuer('https://idp.example.com',
       '/tmp/idp.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL, 300, true, true);

-- The application claim is optional.
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       '/tmp/idp.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub', 'region'], 'azp', 300, true, true);
SELECT iss, app_claim FROM pg_trusted_issuers;

-- Update, including the transition switches, and remove.
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       '/tmp/idp.jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region'], NULL, 60, false, false);
SELECT iss, jwks_uri, aud, included_claims, app_claim, max_token_lifetime,
       jwks_ttl, enforce_exp, enforce_aud
  FROM pg_trusted_issuers;

-- Only superusers may manage the list.
CREATE ROLE regress_ti_reader;
SET ROLE regress_ti_reader;
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_create_trusted_issuer('https://idp3.example.com',
       '/tmp/idp3.jwks', 'aod', 'roles', 'sub', 3600,
       ARRAY['sub'], NULL, 300, true, true);
SELECT pg_alter_trusted_issuer('https://idp.example.com',
       '/tmp/idp.jwks2', 'aod2', 'roles', 'sub', 1800,
       ARRAY['sub', 'region'], NULL, 60, false, false);
SELECT pg_drop_trusted_issuer('https://idp.example.com');
RESET ROLE;
SELECT count(*) FROM pg_trusted_issuers;
DROP ROLE regress_ti_reader;

SELECT pg_drop_trusted_issuer('https://idp.example.com');
SELECT count(*) FROM pg_trusted_issuers;
SELECT pg_drop_trusted_issuer('https://idp.example.com');
