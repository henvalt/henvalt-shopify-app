-- Production-lineage candidate: serialize customer eligibility with the legacy MailerSend token-returning egress RPC.
-- Consent/suppression writers and the production token-authorization RPC take
-- the same tenant + normalized-recipient advisory transaction lock before their
-- customer or delivery-lifecycle row locks. This prevents stale authorization
-- reads and reduces lock-order inversion inside the database transaction.
-- It does NOT hold a lock across the subsequent external MailerSend HTTP request.
-- Candidate only. Do not apply to either live database without the approved migration-lineage and caller review.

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

-- Customer-level lock serializes email/consent/privacy mutations for one
-- customer even when the email address itself changes during concurrent writes.
CREATE OR REPLACE FUNCTION henvalt.lock_customer_communication_customer(
  p_tenant_id uuid,
  p_customer_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  IF p_tenant_id IS NULL OR p_customer_id IS NULL THEN
    RETURN;
  END IF;
  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'henvalt:customer-communication-customer:' || p_tenant_id::text || ':' || p_customer_id::text,
      0
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_customer(uuid,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_customer(uuid,uuid) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_customer_communication_customer(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.lock_customer_communication_customer_set(
  p_tenant_id uuid,
  p_customer_ids uuid[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_customer_id uuid;
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'COMMUNICATION_TENANT_REQUIRED' USING ERRCODE = '22023';
  END IF;
  FOR v_customer_id IN
    SELECT DISTINCT candidate.customer_id
      FROM unnest(COALESCE(p_customer_ids, ARRAY[]::uuid[])) AS candidate(customer_id)
     WHERE candidate.customer_id IS NOT NULL
     ORDER BY candidate.customer_id
  LOOP
    PERFORM henvalt.lock_customer_communication_customer(p_tenant_id, v_customer_id);
  END LOOP;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_customer_set(uuid,uuid[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_customer_communication_customer_set(uuid,uuid[]) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_customer_communication_customer_set(uuid,uuid[]) TO service_role;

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
    E'BEGIN\n  PERFORM henvalt.lock_customer_communication_customer(\n    p_tenant_id,\n    (SELECT c.id FROM henvalt.customers c\n      WHERE c.tenant_id = p_tenant_id\n        AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n      ORDER BY c.created_at ASC LIMIT 1)\n  );\n  PERFORM henvalt.lock_customer_communication_identity_pair(\n    p_tenant_id,\n    p_email,\n    (SELECT c.email FROM henvalt.customers c\n      WHERE c.tenant_id = p_tenant_id\n        AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n      ORDER BY c.created_at ASC LIMIT 1)\n  );',
    ''
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SHOPIFY_CONSENT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Generic customer upsert: same key before any customer mutation, including
  -- webhook-driven identity/email/consent changes.
  v_oid := to_regprocedure('henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UPSERT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    'IF v_customer_id IS NULL THEN',
    E'IF v_customer_id IS NOT NULL THEN\n  PERFORM henvalt.lock_customer_communication_customer(p_tenant_id, v_customer_id);\n  PERFORM henvalt.lock_customer_communication_identity_pair(\n    p_tenant_id,\n    p_email,\n    (SELECT c.email FROM henvalt.customers c WHERE c.id = v_customer_id AND c.tenant_id = p_tenant_id)\n  );\nEND IF;\n\nIF v_customer_id IS NULL THEN'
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
    E'\nbegin\n  PERFORM henvalt.lock_customer_communication_customer_set(\n    p_tenant_id,\n    ARRAY(SELECT c.id FROM henvalt.customers c\n       WHERE c.tenant_id = p_tenant_id\n         AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n       ORDER BY c.id)\n  );\n  PERFORM henvalt.lock_customer_communication_identity_set(\n    p_tenant_id,\n    ARRAY[v_email] || COALESCE((\n      SELECT array_agg(c.email) FROM henvalt.customers c\n       WHERE c.tenant_id = p_tenant_id\n         AND c.shopify_customer_id = NULLIF(btrim(p_shopify_customer_id), '''')\n    ), ARRAY[]::text[])\n  );\n'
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
    E'PERFORM henvalt.lock_customer_communication_customer(\n    v_tenant,\n    (SELECT c.id FROM henvalt.customers c WHERE c.tenant_id = v_tenant AND lower(btrim(c.email)) = lower(btrim(v_sender)) ORDER BY c.created_at ASC LIMIT 1)\n  );\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant, v_sender);\n\n  INSERT INTO henvalt.conversation_messages ('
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
    E'IF v_tenant IS NOT NULL AND v_email IS NOT NULL\n     AND v_type IN (''activity.hard_bounced'', ''activity.unsubscribed'', ''activity.spam_complaint'', ''activity.suppressed'') THEN\n    PERFORM henvalt.lock_customer_communication_customer(\n      v_tenant,\n      (SELECT c.id FROM henvalt.customers c WHERE c.tenant_id = v_tenant AND lower(btrim(c.email)) = lower(btrim(v_email)) ORDER BY c.created_at ASC LIMIT 1)\n    );\n    PERFORM henvalt.lock_customer_communication_identity(v_tenant, v_email);\n  END IF;\n\n  IF v_tenant IS NOT NULL AND v_mid IS NOT NULL THEN'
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
    E'IF v_token_id IS NULL THEN\n    RETURN false;\n  END IF;\n\n  IF v_used_at IS NOT NULL THEN\n    RETURN true;\n  END IF;\n\n  PERFORM henvalt.lock_customer_communication_customer(v_tenant_id, v_customer_id);\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_email);\n  PERFORM 1 FROM henvalt.customers c\n   WHERE c.id = v_customer_id AND c.tenant_id = v_tenant_id\n   FOR UPDATE;\n  IF NOT FOUND THEN RETURN false; END IF;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_UNSUBSCRIBE_KEY_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- The provider interlock migration renames the original token function to
  -- get_mailersend_token_for_delivery_legacy_v1 and leaves a thin two-argument
  -- wrapper at the public name. Patch the underlying authorization function
  -- when present; fall back to the pre-interlock production shape for isolated
  -- fixture/backfill environments. Never patch the thin wrapper.
  v_oid := COALESCE(
    to_regprocedure('henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)'),
    to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)')
  );
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_LEGACY_TOKEN_AUTHORIZER_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    '  v_sender_domain text;',
    E'  v_sender_domain text;\n  v_recipient_email text;\n  v_opportunity_id uuid;\n  v_customer_id uuid;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'PRODUCTION_MAILERSEND_TOKEN_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    '  UPDATE henvalt.delivery_requests dr',
    $anchor$  SELECT lower(btrim(dr.recipient_reference)), dr.opportunity_id
    INTO v_recipient_email, v_opportunity_id
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id
     AND dr.tenant_id = p_tenant_id
     AND dr.status = 'UNKNOWN'
     AND dr.channel = 'EMAIL'
     AND lower(COALESCE(dr.provider, '')) = 'mailersend';

  IF v_recipient_email IS NULL OR v_opportunity_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_IDENTITY_REQUIRED' USING ERRCODE = '42501';
  END IF;

  -- Discover the stable customer ID without taking a row lock, then acquire
  -- customer identity before recipient identity. Re-read under both locks below.
  SELECT c.id
    INTO v_customer_id
    FROM henvalt.opportunities o
    JOIN henvalt.customers c
      ON c.id = o.customer_id
     AND c.tenant_id = o.tenant_id
   WHERE o.id = v_opportunity_id
     AND o.tenant_id = p_tenant_id
     AND lower(btrim(c.email)) = v_recipient_email;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_CUSTOMER_NOT_FOUND' USING ERRCODE = '42501';
  END IF;

  PERFORM henvalt.lock_customer_communication_customer(p_tenant_id, v_customer_id);
  PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_recipient_email);

  SELECT c.id
    INTO v_customer_id
    FROM henvalt.opportunities o
    JOIN henvalt.customers c
      ON c.id = o.customer_id
     AND c.tenant_id = o.tenant_id
   WHERE o.id = v_opportunity_id
     AND o.tenant_id = p_tenant_id
     AND lower(btrim(c.email)) = v_recipient_email
   FOR SHARE OF c;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_CUSTOMER_NOT_FOUND' USING ERRCODE = '42501';
  END IF;

  UPDATE henvalt.delivery_requests dr$anchor$
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'PRODUCTION_MAILERSEND_TOKEN_LOCK_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    '     AND dr.provider_claimed_at IS NULL',
    E'     AND dr.provider_claimed_at IS NULL\n     AND lower(btrim(dr.recipient_reference)) = v_recipient_email\n     AND dr.opportunity_id = v_opportunity_id'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'PRODUCTION_MAILERSEND_TOKEN_IDENTITY_RECHECK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
