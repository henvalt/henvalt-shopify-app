-- Retry-generation credential release is bound to the exact live retry-job lease.
-- Candidate-only: apply to the isolated staging database after review; never production by default.

CREATE OR REPLACE FUNCTION henvalt.get_mailersend_token_for_delivery(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_retry_job_id uuid,
  p_retry_worker_id text,
  p_generation_number integer
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'henvalt', 'vault', 'pg_temp'
AS $function$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE = '42501';
  END IF;

  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL
     OR p_retry_job_id IS NULL OR NULLIF(btrim(p_retry_worker_id), '') IS NULL
     OR p_generation_number NOT IN (2, 3) THEN
    RAISE EXCEPTION 'DELIVERY_RETRY_EGRESS_IDENTITY_REQUIRED'
      USING ERRCODE = '22023';
  END IF;

  -- This locks intervention -> request -> job and renews only the exact
  -- current lease. A stale worker cannot release a tenant provider secret.
  PERFORM henvalt.renew_delivery_retry_job_lease(
    p_tenant_id,
    p_delivery_request_id,
    p_retry_job_id,
    p_retry_worker_id,
    p_generation_number
  );

  PERFORM henvalt.assert_provider_sending_enabled();

  IF EXISTS (
    SELECT 1
      FROM henvalt.delivery_requests dr
      JOIN henvalt.messages m
        ON m.id = dr.message_reference
       AND m.tenant_id = dr.tenant_id
     WHERE dr.id = p_delivery_request_id
       AND dr.tenant_id = p_tenant_id
       AND dr.generation_number = p_generation_number
       AND m.metadata->>'test_only' = 'true'
  ) THEN
    RAISE EXCEPTION 'HENVALT_ONE_OFF_TEST_SEND_DISABLED'
      USING ERRCODE = '42501';
  END IF;

  -- The canonical Vault lookup still performs tenant, eligibility, consent,
  -- suppression, sender-domain and single-claim checks. It is called only
  -- after the retry lease has been validated and renewed above.
  RETURN henvalt.get_mailersend_token_for_delivery_legacy_v1(
    p_tenant_id,
    p_delivery_request_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.get_mailersend_token_for_delivery(
  uuid, uuid, uuid, text, integer
) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION henvalt.get_mailersend_token_for_delivery(
  uuid, uuid, uuid, text, integer
) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.get_mailersend_token_for_delivery(
  uuid, uuid, uuid, text, integer
) TO service_role;

COMMENT ON FUNCTION henvalt.get_mailersend_token_for_delivery(
  uuid, uuid, uuid, text, integer
) IS 'Releases a MailerSend tenant credential only for generation 2/3 after validating and renewing the exact claimed delivery retry job lease; candidate-only until isolated staging acceptance.';
