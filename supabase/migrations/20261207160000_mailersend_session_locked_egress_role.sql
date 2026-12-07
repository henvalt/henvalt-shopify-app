-- Candidate-only least-privilege login for the session-locked MailerSend egress worker.
-- Set this role's password manually after review; never store it in migrations or Git.
-- Connect through the Supabase SESSION pooler on port 5432, never transaction mode 6543.

BEGIN;

DO $role$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'henvalt_mailersend_egress') THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_ROLE_ALREADY_EXISTS_REVIEW_PRIVILEGES';
  END IF;

  CREATE ROLE henvalt_mailersend_egress
    LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
END;
$role$;

ALTER ROLE henvalt_mailersend_egress
  SET statement_timeout = '5s';
ALTER ROLE henvalt_mailersend_egress
  SET lock_timeout = '10s';
ALTER ROLE henvalt_mailersend_egress
  SET idle_session_timeout = '20s';
ALTER ROLE henvalt_mailersend_egress
  SET idle_in_transaction_session_timeout = '5s';
ALTER ROLE henvalt_mailersend_egress
  SET search_path = pg_catalog, henvalt;

GRANT CONNECT ON DATABASE postgres TO henvalt_mailersend_egress;
GRANT USAGE ON SCHEMA henvalt TO henvalt_mailersend_egress;

-- Return only the normalized recipient for one exact tenant/request. The
-- SECURITY DEFINER wrapper avoids granting the worker direct table SELECT,
-- which could be silently filtered by RLS or broaden its data access.
CREATE OR REPLACE FUNCTION henvalt.get_mailersend_delivery_recipient_for_egress(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_recipient text;
BEGIN
  IF session_user <> 'henvalt_mailersend_egress' THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT lower(btrim(dr.recipient_reference))
    INTO v_recipient
    FROM henvalt.delivery_requests dr
   WHERE dr.tenant_id = p_tenant_id
     AND dr.id = p_delivery_request_id;

  RETURN v_recipient;
END;
$function$;

ALTER FUNCTION henvalt.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  OWNER TO postgres;
REVOKE ALL ON FUNCTION henvalt.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION henvalt.get_mailersend_delivery_recipient_for_egress(uuid, uuid)
  TO henvalt_mailersend_egress;

-- Both routines are SECURITY DEFINER authorization boundaries. The worker
-- receives no direct write grants on delivery, customer, consent, or Vault data.
GRANT EXECUTE ON FUNCTION henvalt.get_mailersend_token_for_delivery(uuid, uuid)
  TO henvalt_mailersend_egress;

-- The existing v2 final-fence chain includes mark_mailersend_provider_egress_started,
-- which checks auth.role() = service_role. Do not let the worker set that claim
-- itself. This narrow SECURITY DEFINER wrapper sets it transaction-locally
-- only after verifying the dedicated database login.
CREATE OR REPLACE FUNCTION henvalt.begin_mailersend_delivery_egress_v2_for_egress(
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
AS $function$
BEGIN
  IF session_user <> 'henvalt_mailersend_egress' THEN
    RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED' USING ERRCODE = '42501';
  END IF;

  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  RETURN henvalt.begin_mailersend_delivery_egress_v2(
    p_tenant_id, p_delivery_request_id, p_attempt_id, p_claim_token,
    p_fence_epoch, p_retry_job_id, p_retry_worker_id, p_generation_number
  );
END;
$function$;

ALTER FUNCTION henvalt.begin_mailersend_delivery_egress_v2_for_egress(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) OWNER TO postgres;
REVOKE ALL ON FUNCTION henvalt.begin_mailersend_delivery_egress_v2_for_egress(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION henvalt.begin_mailersend_delivery_egress_v2_for_egress(
  uuid, uuid, uuid, text, bigint, uuid, text, integer
) TO henvalt_mailersend_egress;

COMMIT;

-- Operator step, outside this migration:
-- ALTER ROLE henvalt_mailersend_egress PASSWORD '<fresh random secret>';
-- Store the resulting Supabase SESSION-pooler URL (port 5432) as the
-- Cloudflare Worker DATABASE_URL secret. Never use the postgres superuser.
