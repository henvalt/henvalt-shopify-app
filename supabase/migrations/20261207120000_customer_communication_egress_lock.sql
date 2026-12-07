-- Candidate-only serialization of customer communication eligibility with provider egress.
-- Every consent/suppression writer and the final MailerSend egress marker must take
-- the same tenant + normalized-recipient advisory transaction lock before any
-- customer or delivery-lifecycle row lock. This prevents both stale consent reads
-- and the intervention/request lock inversion.
-- Do not apply to production or integrated staging without the approved lineage plan.

BEGIN;

CREATE OR REPLACE FUNCTION henvalt.lock_customer_communication_identity(
  p_tenant_id uuid,
  p_email text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_email text := lower(NULLIF(btrim(COALESCE(p_email, '')), ''));
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'COMMUNICATION_TENANT_REQUIRED'
      USING ERRCODE = '22023';
  END IF;
  IF v_email IS NULL THEN
    RETURN;
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'henvalt:customer-communication:' || p_tenant_id::text || ':' || v_email,
      0
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity(uuid,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity(uuid,text) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_customer_communication_identity(uuid,text) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.lock_customer_communication_identity_set(
  p_tenant_id uuid,
  p_emails text[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_emails text[];
  v_email text;
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'COMMUNICATION_TENANT_REQUIRED' USING ERRCODE = '22023';
  END IF;

  SELECT array_agg(normalized.email ORDER BY normalized.email)
    INTO v_emails
    FROM (
      SELECT DISTINCT lower(NULLIF(btrim(candidate.email), '')) AS email
        FROM unnest(COALESCE(p_emails, ARRAY[]::text[])) AS candidate(email)
       WHERE NULLIF(btrim(candidate.email), '') IS NOT NULL
    ) normalized;

  FOREACH v_email IN ARRAY COALESCE(v_emails, ARRAY[]::text[]) LOOP
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_email);
  END LOOP;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity_set(uuid,text[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity_set(uuid,text[]) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_customer_communication_identity_set(uuid,text[]) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.lock_customer_communication_identity_pair(
  p_tenant_id uuid,
  p_email_a text,
  p_email_b text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_a text := lower(NULLIF(btrim(COALESCE(p_email_a, '')), ''));
  v_b text := lower(NULLIF(btrim(COALESCE(p_email_b, '')), ''));
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'COMMUNICATION_TENANT_REQUIRED' USING ERRCODE = '22023';
  END IF;
  IF v_a IS NULL AND v_b IS NULL THEN RETURN; END IF;
  IF v_a IS NULL THEN
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_b);
  ELSIF v_b IS NULL OR v_a = v_b THEN
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_a);
  ELSIF v_a < v_b THEN
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_a);
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_b);
  ELSE
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_b);
    PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_a);
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity_pair(uuid,text,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_identity_pair(uuid,text,text) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_customer_communication_identity_pair(uuid,text,text) TO service_role;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
BEGIN
  -- Shopify consent: acquire the communication key before the existing customer
  -- SELECT ... FOR UPDATE and before its delivery/intervention cascade.
  v_oid := to_regprocedure('henvalt.apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SHOPIFY_CONSENT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := regexp_replace(
    v_definition,
    'BEGIN',
    E'BEGIN\n  PERFORM henvalt.lock_customer_communication_identity_pair(\n    p_tenant_id,\n    p_email,\n    (SELECT c.email FROM henvalt.customers c\n      WHERE c.tenant_id = p_tenant_id\n        AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n      ORDER BY c.created_at DESC LIMIT 1)\n  );',
    ''
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SHOPIFY_CONSENT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Generic customer upsert: same key before any customer mutation, including
  -- webhook-driven identity/email/consent changes.
  v_oid := to_regprocedure('henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UPSERT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := regexp_replace(
    v_definition,
    'BEGIN',
    E'BEGIN\n  PERFORM henvalt.lock_customer_communication_identity_pair(\n    p_tenant_id,\n    p_email,\n    (SELECT c.email FROM henvalt.customers c\n      WHERE c.tenant_id = p_tenant_id\n        AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n      ORDER BY c.created_at DESC LIMIT 1)\n  );',
    ''
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UPSERT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Customer privacy erasure removes suppression rows and deletes the customer.
  -- Lock the supplied email and every current email for this Shopify customer ID
  -- before any destructive or lifecycle updates.
  v_oid := to_regprocedure('henvalt.redact_shopify_customer_data(uuid,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_REDACTION_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    E'\nbegin\n',
    E'\nbegin\n  PERFORM henvalt.lock_customer_communication_identity_set(\n    p_tenant_id,\n    ARRAY[v_email] || COALESCE((\n      SELECT array_agg(c.email) FROM henvalt.customers c\n       WHERE c.tenant_id = p_tenant_id\n         AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n    ), ARRAY[]::text[])\n  );\n'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_REDACTION_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Inbound reply opt-out: lock the sender identity before customer consent or
  -- suppression writes. Locking for ordinary matched replies is safe and keeps
  -- the operation order uniform.
  v_oid := to_regprocedure('henvalt.process_mailersend_inbound_reply(jsonb,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_INBOUND_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    'INSERT INTO henvalt.conversation_messages (',
    E'PERFORM henvalt.lock_customer_communication_identity(v_tenant, v_sender);\n\n  INSERT INTO henvalt.conversation_messages ('
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_INBOUND_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Provider webhook: take the same lock before result settlement (which locks
  -- intervention/request rows) and before any bounce/unsubscribe suppression.
  v_oid := to_regprocedure('henvalt.process_mailersend_webhook_event(jsonb,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_WEBHOOK_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    'IF v_tenant IS NOT NULL AND v_mid IS NOT NULL THEN',
    E'IF v_tenant IS NOT NULL AND v_email IS NOT NULL\n     AND v_type IN (''activity.hard_bounced'', ''activity.unsubscribed'', ''activity.spam_complaint'', ''activity.suppressed'') THEN\n    PERFORM henvalt.lock_customer_communication_identity(v_tenant, v_email);\n  END IF;\n\n  IF v_tenant IS NOT NULL AND v_mid IS NOT NULL THEN'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_WEBHOOK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Public unsubscribe: lock the token first, then the shared communication key,
  -- then the customer row. Do not take the customer row lock before the key.
  v_oid := to_regprocedure('henvalt.unsubscribe_customer_by_token(text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UNSUBSCRIBE_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition, 'FOR UPDATE OF ut, c;', 'FOR UPDATE OF ut;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UNSUBSCRIBE_LOCK_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    E'IF v_token_id IS NULL THEN\n    RETURN false;\n  END IF;\n\n  IF v_used_at IS NOT NULL THEN\n    RETURN true;\n  END IF;',
    E'IF v_token_id IS NULL THEN\n    RETURN false;\n  END IF;\n\n  IF v_used_at IS NOT NULL THEN\n    RETURN true;\n  END IF;\n\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_email);\n  PERFORM 1 FROM henvalt.customers c\n   WHERE c.id = v_customer_id AND c.tenant_id = v_tenant_id\n   FOR UPDATE;\n  IF NOT FOUND THEN RETURN false; END IF;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UNSUBSCRIBE_KEY_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Final provider boundary: take the communication key before the canonical
  -- intervention -> request locks, then re-read consent and suppression while
  -- all participating writers are excluded by that key.
  v_oid := to_regprocedure('henvalt.mark_mailersend_provider_egress_started(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_EGRESS_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    '  v_request henvalt.delivery_requests%ROWTYPE;',
    E'  v_request henvalt.delivery_requests%ROWTYPE;\n  v_recipient_email text;\n  v_opportunity_id uuid;\n  v_customer_id uuid;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_EGRESS_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    'SELECT dr.intervention_id INTO v_intervention_id',
    'SELECT dr.intervention_id, dr.opportunity_id, lower(btrim(dr.recipient_reference)) INTO v_intervention_id, v_opportunity_id, v_recipient_email'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_EGRESS_RECIPIENT_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    $anchor$IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  SELECT * INTO v_intervention$anchor$,
    $replacement$IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_recipient_email);

  -- Lock the customer row before lifecycle rows. This also closes the race where
  -- a concurrent email update read its previous address before obtaining locks.
  SELECT c.id INTO v_customer_id
    FROM henvalt.opportunities o
    JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id
   WHERE o.id = v_opportunity_id
     AND o.tenant_id = p_tenant_id
   FOR SHARE OF c;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_CUSTOMER_NOT_FOUND'; END IF;

  SELECT * INTO v_intervention$replacement$
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_EGRESS_LOCK_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    $anchor$IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  IF v_intervention.status <> 'SENDING'$anchor$,
    $replacement$IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM henvalt.opportunities o
      JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id
     WHERE o.id = v_request.opportunity_id
       AND o.tenant_id = p_tenant_id
       AND c.email_consent IS TRUE
       AND lower(btrim(c.email)) = lower(btrim(v_request.recipient_reference))
       AND NOT EXISTS (
         SELECT 1 FROM henvalt.email_suppressions es
          WHERE es.tenant_id = p_tenant_id AND es.active IS TRUE
            AND (es.customer_id = c.id OR lower(btrim(es.email_normalized)) = lower(btrim(v_request.recipient_reference)))
       )
  ) OR COALESCE((henvalt.evaluate_opportunity_communication_eligibility(
    p_tenant_id, v_request.opportunity_id
  )->>'allowed')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'DELIVERY_COMMUNICATION_NOT_ELIGIBLE';
  END IF;

  IF v_intervention.status <> 'SENDING'$replacement$
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_EGRESS_RECHECK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
