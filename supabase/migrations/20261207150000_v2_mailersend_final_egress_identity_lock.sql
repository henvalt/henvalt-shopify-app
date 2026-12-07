-- Candidate-only v2 final egress serialization.
-- Acquire the customer identity lock and then the tenant + normalized recipient
-- transaction lock used by consent, suppression, unsubscribe and privacy writers
-- BEFORE parent/request row locks. This protects concurrent customer email changes.
--
-- This creates a linearized database authorization boundary only. The xact
-- lock is released when this RPC commits, before the Edge Function's HTTP POST.
-- It does not hold a lock across MailerSend network I/O.
--
-- This migration intentionally fails if the v2 function or shared identity
-- lock helper is absent. It is not safe to apply before the corresponding
-- v2 delivery lineage and PR #55 identity-lock migration are installed.

BEGIN;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_anchor text := $anchor$  IF p_retry_job_id IS NOT NULL OR p_retry_worker_id IS NOT NULL OR p_generation_number IS NOT NULL THEN$anchor$;
  v_insert text := $insert$  -- Global order: customer identity, then recipient, then
  -- retry lease (intervention -> request -> job row locks).
  PERFORM henvalt.lock_customer_communication_customer(
    p_tenant_id,
    (SELECT o.customer_id
       FROM henvalt.delivery_requests dr
       JOIN henvalt.opportunities o
         ON o.id = dr.opportunity_id
        AND o.tenant_id = dr.tenant_id
      WHERE dr.id = p_delivery_request_id
        AND dr.tenant_id = p_tenant_id)
  );

  PERFORM henvalt.lock_customer_communication_identity(
    p_tenant_id,
    (SELECT dr.recipient_reference
       FROM henvalt.delivery_requests dr
      WHERE dr.id = p_delivery_request_id
        AND dr.tenant_id = p_tenant_id)
  );

  -- Re-check that the immutable delivery recipient is still the current
  -- customer email after both identity locks have been acquired.
  IF NOT EXISTS (
    SELECT 1
      FROM henvalt.delivery_requests dr
      JOIN henvalt.opportunities o
        ON o.id = dr.opportunity_id
       AND o.tenant_id = dr.tenant_id
      JOIN henvalt.customers c
        ON c.id = o.customer_id
       AND c.tenant_id = o.tenant_id
     WHERE dr.id = p_delivery_request_id
       AND dr.tenant_id = p_tenant_id
       AND lower(btrim(dr.recipient_reference)) = lower(btrim(c.email))
  ) THEN
    RETURN false;
  END IF;

$insert$;
BEGIN
  IF to_regprocedure('henvalt.lock_customer_communication_customer(uuid,uuid)') IS NULL
     OR to_regprocedure('henvalt.lock_customer_communication_identity(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'V2_FINAL_EGRESS_COMMUNICATION_LOCK_HELPER_MISSING';
  END IF;

  v_oid := to_regprocedure(
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)'
  );
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'V2_FINAL_EGRESS_RPC_MISSING';
  END IF;

  v_definition := pg_get_functiondef(v_oid);
  IF position('lock_customer_communication_identity' IN v_definition) > 0
     OR position('lock_customer_communication_customer' IN v_definition) > 0 THEN
    RAISE EXCEPTION 'V2_FINAL_EGRESS_LOCK_ALREADY_PRESENT_REVIEW_LINEAGE';
  END IF;

  v_patched := replace(v_definition, v_anchor, v_insert || v_anchor);
  IF v_patched = v_definition THEN
    RAISE EXCEPTION 'V2_FINAL_EGRESS_IDENTITY_LOCK_PATCH_ANCHOR_MISSING';
  END IF;

  EXECUTE v_patched;
END;
$patch$;

COMMIT;
