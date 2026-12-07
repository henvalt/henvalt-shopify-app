-- Candidate-only least-privilege login for the session-locked MailerSend egress worker.
-- Set this role's password manually after review; never store it in migrations or Git.
-- Connect through the Supabase SESSION pooler on port 5432, never transaction mode 6543.

BEGIN;

DO $preflight$
DECLARE
  v_oid regprocedure;
  v_security_definer boolean;
BEGIN
  v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_LEGACY_TOKEN_RPC_MISSING'; END IF;
  SELECT p.prosecdef INTO v_security_definer FROM pg_proc p WHERE p.oid = v_oid;
  IF v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'MAILERSEND_LEGACY_TOKEN_RPC_MUST_BE_SECURITY_DEFINER';
  END IF;

  v_oid := to_regprocedure('henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_V2_FINAL_EGRESS_RPC_MISSING'; END IF;
  SELECT p.prosecdef INTO v_security_definer FROM pg_proc p WHERE p.oid = v_oid;
  IF v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'MAILERSEND_V2_FINAL_EGRESS_RPC_MUST_BE_SECURITY_DEFINER';
  END IF;

  v_oid := to_regprocedure('henvalt.lock_customer_communication_customer(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'CUSTOMER_COMMUNICATION_CUSTOMER_LOCK_MISSING'; END IF;
  SELECT p.prosecdef INTO v_security_definer FROM pg_proc p WHERE p.oid = v_oid;
  IF v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'CUSTOMER_COMMUNICATION_CUSTOMER_LOCK_MUST_BE_SECURITY_DEFINER';
  END IF;

  v_oid := to_regprocedure('henvalt.lock_customer_communication_identity(uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'CUSTOMER_COMMUNICATION_IDENTITY_LOCK_MISSING'; END IF;
  SELECT p.prosecdef INTO v_security_definer FROM pg_proc p WHERE p.oid = v_oid;
  IF v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'CUSTOMER_COMMUNICATION_IDENTITY_LOCK_MUST_BE_SECURITY_DEFINER';
  END IF;

  v_oid := to_regprocedure('henvalt.mark_mailersend_provider_egress_started(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_V2_PROVIDER_EGRESS_MARKER_MISSING'; END IF;
  SELECT p.prosecdef INTO v_security_definer FROM pg_proc p WHERE p.oid = v_oid;
  IF v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'MAILERSEND_V2_PROVIDER_EGRESS_MARKER_MUST_BE_SECURITY_DEFINER';
  END IF;
END;
$preflight$;

DO $role$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'henvalt_mailersend_egress') THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_ROLE_ALREADY_EXISTS_REVIEW_PRIVILEGES';
  END IF;

  CREATE ROLE henvalt_mailersend_egress
    LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
    CONNECTION LIMIT 10;
END;
$role$;

CREATE SCHEMA henvalt_egress AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA henvalt_egress FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA henvalt_egress TO henvalt_mailersend_egress;

ALTER ROLE henvalt_mailersend_egress
  SET statement_timeout = '5s';
ALTER ROLE henvalt_mailersend_egress
  SET lock_timeout = '10s';
ALTER ROLE henvalt_mailersend_egress
  SET idle_session_timeout = '20s';
ALTER ROLE henvalt_mailersend_egress
  SET idle_in_transaction_session_timeout = '5s';
ALTER ROLE henvalt_mailersend_egress
  SET search_path = pg_catalog, henvalt_egress;

GRANT CONNECT ON DATABASE postgres TO henvalt_mailersend_egress;

-- The role can see only these three wrappers in the dedicated schema. It has
-- no USAGE on henvalt, no table SELECT/WRITE, no Vault access, and no membership
-- in service_role. The wrappers run as postgres and check session_user.

ALTER FUNCTION henvalt.get_mailersend_token_for_delivery(uuid, uuid)
  OWNER TO postgres;
ALTER FUNCTION henvalt.begin_mailersend_delivery_egress_v2(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) OWNER TO postgres;
ALTER FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid, uuid)
  OWNER TO postgres;

CREATE OR REPLACE FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS TABLE(recipient text, customer_id uuid, customer_email text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $identity$
BEGIN
  IF session_user <> 'henvalt_mailersend_egress' THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT lower(btrim(dr.recipient_reference)), c.id, lower(btrim(c.email))
    INTO recipient, customer_id, customer_email
    FROM henvalt.delivery_requests dr
    JOIN henvalt.opportunities o
      ON o.id = dr.opportunity_id
     AND o.tenant_id = dr.tenant_id
    JOIN henvalt.customers c
      ON c.id = o.customer_id
     AND c.tenant_id = o.tenant_id
   WHERE dr.tenant_id = p_tenant_id
     AND dr.id = p_delivery_request_id;

  IF recipient IS NULL OR customer_id IS NULL OR customer_email IS NULL THEN
    RETURN;
  END IF;
  RETURN NEXT;
END;
$identity$;

CREATE OR REPLACE FUNCTION henvalt_egress.get_mailersend_token_for_delivery(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $legacy$
BEGIN
  IF session_user <> 'henvalt_mailersend_egress' THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED' USING ERRCODE = '42501';
  END IF;

  RETURN henvalt.get_mailersend_token_for_delivery(p_tenant_id, p_delivery_request_id);
END;
$legacy$;

CREATE OR REPLACE FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_attempt_id uuid,
  p_claim_token text,
  p_fence_epoch bigint,
  p_retry_job_id uuid DEFAULT NULL,
  p_retry_worker_id text DEFAULT NULL,
  p_generation_number integer DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $v2$
BEGIN
  IF session_user <> 'henvalt_mailersend_egress' THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- mark_mailersend_provider_egress_started checks auth.role(). Set the claim
  -- only inside this SECURITY DEFINER wrapper, never from the Worker session.
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  RETURN henvalt.begin_mailersend_delivery_egress_v2(
    p_tenant_id, p_delivery_request_id, p_attempt_id, p_claim_token,
    p_fence_epoch, p_retry_job_id, p_retry_worker_id, p_generation_number
  );
END;
$v2$;

ALTER FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  OWNER TO postgres;
ALTER FUNCTION henvalt_egress.get_mailersend_token_for_delivery(uuid, uuid)
  OWNER TO postgres;
ALTER FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) OWNER TO postgres;

REVOKE ALL ON FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION henvalt_egress.get_mailersend_token_for_delivery(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  TO henvalt_mailersend_egress;
GRANT EXECUTE ON FUNCTION henvalt_egress.get_mailersend_token_for_delivery(uuid, uuid)
  TO henvalt_mailersend_egress;
GRANT EXECUTE ON FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) TO henvalt_mailersend_egress;

COMMIT;

-- Operator step, outside this migration:
-- ALTER ROLE henvalt_mailersend_egress PASSWORD '<fresh random secret>';
-- Store the resulting Supabase SESSION-pooler URL (port 5432) as the
-- Cloudflare Worker DATABASE_URL secret. Never use the postgres superuser.
