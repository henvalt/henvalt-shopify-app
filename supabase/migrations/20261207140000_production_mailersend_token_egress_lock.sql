-- Production-lineage candidate: serialize final MailerSend send-start authorization.
-- Customer/recipient writers take the tenant + normalized-recipient advisory
-- transaction lock before customer/order/delivery lifecycle row locks. Global
-- tenant controls take an exclusive tenant egress lock. The companion strict
-- Edge Function candidate holds matching session-level locks across the bounded
-- provider HTTP handoff; this SQL migration alone does not span external HTTP.
-- Candidate only. Do not apply to either live database without the approved
-- migration-lineage, active caller review, and staging acceptance.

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

-- Tenant-level exclusive key for eligibility switches that affect every
-- recipient (Shopify uninstall, recovery settings and sender profile changes).
CREATE OR REPLACE FUNCTION henvalt.lock_tenant_mailersend_egress(p_tenant_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_REQUIRED' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(
    hashtextextended('henvalt:mailer-send-tenant:' || p_tenant_id::text, 0)
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.lock_tenant_mailersend_egress(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.lock_tenant_mailersend_egress(uuid) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.lock_tenant_mailersend_egress(uuid) TO service_role;

-- These two tables have lock-aware RPC writers. Revoke direct service-role
-- mutation so callers cannot bypass the required tenant-before-row lock order.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE henvalt.billing_accounts, henvalt.session_aliases
  FROM service_role;
GRANT SELECT ON TABLE henvalt.billing_accounts, henvalt.session_aliases TO service_role;

-- Attempt usage measurements are emitted by record_delivery_result after it
-- takes the tenant eligibility and reservation locks. Prevent callers from
-- bypassing that serialization with direct attempt writes.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE henvalt.delivery_attempts
  FROM PUBLIC, anon, authenticated, service_role;

-- Email usage has a trigger-only writer path; preserve existing service-role
-- access but make every direct mutation participate in the tenant lock.
CREATE OR REPLACE FUNCTION henvalt.guard_tenant_mailersend_egress()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_old_tenant_id uuid;
  v_new_tenant_id uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_old_tenant_id := OLD.tenant_id;
    PERFORM henvalt.lock_tenant_mailersend_egress(v_old_tenant_id);
    RETURN OLD;
  ELSIF TG_OP = 'UPDATE' THEN
    v_old_tenant_id := OLD.tenant_id;
    v_new_tenant_id := NEW.tenant_id;
    IF v_old_tenant_id IS DISTINCT FROM v_new_tenant_id THEN
      IF v_old_tenant_id IS NULL THEN
        PERFORM henvalt.lock_tenant_mailersend_egress(v_new_tenant_id);
      ELSIF v_new_tenant_id IS NULL THEN
        PERFORM henvalt.lock_tenant_mailersend_egress(v_old_tenant_id);
      ELSIF v_old_tenant_id < v_new_tenant_id THEN
        PERFORM henvalt.lock_tenant_mailersend_egress(v_old_tenant_id);
        PERFORM henvalt.lock_tenant_mailersend_egress(v_new_tenant_id);
      ELSE
        PERFORM henvalt.lock_tenant_mailersend_egress(v_new_tenant_id);
        PERFORM henvalt.lock_tenant_mailersend_egress(v_old_tenant_id);
      END IF;
    ELSE
      PERFORM henvalt.lock_tenant_mailersend_egress(v_new_tenant_id);
    END IF;
    RETURN NEW;
  ELSE
    PERFORM henvalt.lock_tenant_mailersend_egress(NEW.tenant_id);
    RETURN NEW;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_tenant_mailersend_egress() FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.guard_tenant_mailersend_egress() FROM anon, authenticated;

DROP TRIGGER IF EXISTS email_usage_measurements_mailersend_egress_lock ON henvalt.email_usage_measurements;
CREATE TRIGGER email_usage_measurements_mailersend_egress_lock
BEFORE INSERT OR UPDATE OR DELETE ON henvalt.email_usage_measurements
FOR EACH ROW EXECUTE FUNCTION henvalt.guard_tenant_mailersend_egress();

-- Jurisdiction policy is global (not tenant-scoped). Its row writers take an
-- exclusive global transaction lock; the sender holds the matching shared
-- session lock while the provider handoff is in flight.
CREATE OR REPLACE FUNCTION henvalt.guard_communication_jurisdiction_policy_egress()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  PERFORM pg_advisory_xact_lock(
    hashtextextended('henvalt:mailer-send-global-eligibility', 0)
  );
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_communication_jurisdiction_policy_egress() FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.guard_communication_jurisdiction_policy_egress() FROM anon, authenticated;

DROP TRIGGER IF EXISTS communication_jurisdiction_policy_egress_lock
  ON henvalt.communication_jurisdiction_policies;
CREATE TRIGGER communication_jurisdiction_policy_egress_lock
BEFORE INSERT OR UPDATE OR DELETE ON henvalt.communication_jurisdiction_policies
FOR EACH ROW
EXECUTE FUNCTION henvalt.guard_communication_jurisdiction_policy_egress();

DROP TRIGGER IF EXISTS country_code_registry_mailersend_egress_lock
  ON henvalt.country_code_registry;
CREATE TRIGGER country_code_registry_mailersend_egress_lock
BEFORE INSERT OR UPDATE OR DELETE ON henvalt.country_code_registry
FOR EACH ROW
EXECUTE FUNCTION henvalt.guard_communication_jurisdiction_policy_egress();

-- Atomic per-request usage reservations prevent concurrent sends to different
-- recipients from consuming the same remaining monthly email slot.
CREATE TABLE IF NOT EXISTS henvalt.mailersend_email_usage_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id) ON DELETE CASCADE,
  delivery_request_id uuid NOT NULL,
  reserved_at timestamptz NOT NULL DEFAULT now(),
  state text NOT NULL DEFAULT 'RESERVED'
    CHECK (state IN ('RESERVED','CONSUMED','RELEASED')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, delivery_request_id)
);
CREATE INDEX IF NOT EXISTS mailersend_email_usage_reservations_cycle_idx
  ON henvalt.mailersend_email_usage_reservations(tenant_id, reserved_at)
  WHERE state IN ('RESERVED','CONSUMED');
REVOKE ALL ON TABLE henvalt.mailersend_email_usage_reservations FROM PUBLIC;
REVOKE ALL ON TABLE henvalt.mailersend_email_usage_reservations FROM anon, authenticated, service_role;

-- Recheck billing entitlement at the final credential-release boundary.
-- The earlier PENDING -> UNKNOWN trigger is not sufficient: billing can be
-- cancelled after authorization while a delivery request remains UNKNOWN.
CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_entitlement(
  p_tenant_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_account henvalt.billing_accounts%ROWTYPE;
  v_cycle_start timestamptz;
  v_measured_fee numeric(18,2) := 0;
  v_email_count integer := 0;
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_BILLING_TENANT_REQUIRED'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
    INTO v_account
    FROM henvalt.billing_accounts
   WHERE tenant_id = p_tenant_id;

  IF NOT FOUND OR NOT (
    v_account.status = 'ACTIVE'
    OR (v_account.status = 'PENDING' AND v_account.test_mode IS TRUE)
  ) THEN
    RAISE EXCEPTION 'HENVALT billing entitlement is not active; delivery denied'
      USING ERRCODE = '42501';
  END IF;

  v_cycle_start := COALESCE(v_account.activated_at, now())
    + floor(greatest(
        0,
        extract(epoch FROM (
          now() - COALESCE(v_account.activated_at, now())
        )) / 2592000
      )) * interval '30 days';

  SELECT COALESCE(sum(bm.henvalt_fee), 0)
    INTO v_measured_fee
    FROM henvalt.billing_measurements bm
   WHERE bm.tenant_id = p_tenant_id
     AND bm.currency = v_account.currency
     AND bm.created_at >= v_cycle_start
     AND bm.created_at < v_cycle_start + interval '30 days'
     AND bm.status IN ('MEASURED', 'BILLED');

  IF v_measured_fee >= v_account.usage_cap_amount THEN
    RAISE EXCEPTION 'HENVALT usage cap reached; delivery denied until the next billing interval'
      USING ERRCODE = '42501';
  END IF;

  SELECT (
      SELECT count(*)::integer
        FROM henvalt.mailersend_email_usage_reservations r
       WHERE r.tenant_id = p_tenant_id
         AND r.reserved_at >= v_cycle_start
         AND r.reserved_at < v_cycle_start + interval '30 days'
         AND r.state IN ('RESERVED','CONSUMED')
    ) + (
      SELECT count(*)::integer
        FROM henvalt.email_usage_measurements eum
       WHERE eum.tenant_id = p_tenant_id
         AND eum.created_at >= v_cycle_start
         AND eum.created_at < v_cycle_start + interval '30 days'
         AND NOT EXISTS (
           SELECT 1
             FROM henvalt.delivery_attempts da
             JOIN henvalt.mailersend_email_usage_reservations r
               ON r.tenant_id = da.tenant_id
              AND r.delivery_request_id = da.delivery_request_id
              AND r.state IN ('RESERVED','CONSUMED')
            WHERE da.id = eum.delivery_attempt_id
         )
    )
    INTO v_email_count;

  IF v_email_count >= v_account.monthly_email_limit THEN
    RAISE EXCEPTION 'HENVALT email usage limit reached; delivery denied until the next billing interval'
      USING ERRCODE = '42501';
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.assert_mailersend_delivery_entitlement(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.assert_mailersend_delivery_entitlement(uuid) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.assert_mailersend_delivery_entitlement(uuid) TO service_role;

-- Reserve one monthly email slot atomically. The per-tenant reservation lock is
-- separate from the shared send-eligibility lock so concurrent sends may still
-- proceed after each has reserved a distinct available slot.
CREATE OR REPLACE FUNCTION henvalt.reserve_mailersend_email_usage_slot(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_existing_state text;
  v_has_prior_measurement boolean := false;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RETURN false;
  END IF;

  -- Match the sender/writer hierarchy: tenant eligibility before usage slot.
  PERFORM pg_catalog.pg_advisory_xact_lock_shared(
    pg_catalog.hashtextextended(
      'henvalt:mailer-send-tenant:' || p_tenant_id::text,
      0
    )
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      'henvalt:mailer-send-usage-reservation:' || p_tenant_id::text,
      0
    )
  );

  IF NOT EXISTS (
    SELECT 1
      FROM henvalt.delivery_requests dr
     WHERE dr.id = p_delivery_request_id
       AND dr.tenant_id = p_tenant_id
       AND dr.status = 'UNKNOWN'
       AND dr.channel = 'EMAIL'
       AND lower(COALESCE(dr.provider, '')) = 'mailersend'
       AND dr.provider_claimed_at IS NULL
  ) THEN
    RETURN false;
  END IF;

  SELECT r.state
    INTO v_existing_state
    FROM henvalt.mailersend_email_usage_reservations r
   WHERE r.tenant_id = p_tenant_id
     AND r.delivery_request_id = p_delivery_request_id
   FOR UPDATE;

  IF v_existing_state IN ('RESERVED','CONSUMED') THEN
    RETURN false;
  END IF;

  IF v_existing_state = 'RELEASED' THEN
    SELECT EXISTS (
      SELECT 1
        FROM henvalt.email_usage_measurements eum
        JOIN henvalt.delivery_attempts da
          ON da.id = eum.delivery_attempt_id
       WHERE da.tenant_id = p_tenant_id
         AND da.delivery_request_id = p_delivery_request_id
    ) INTO v_has_prior_measurement;

    -- If an earlier attempt for this request was billable, never reuse its
    -- reservation row for another send; that would hide the earlier usage.
    IF v_has_prior_measurement THEN
      RETURN false;
    END IF;
  END IF;

  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(p_tenant_id);
  EXCEPTION WHEN insufficient_privilege THEN
    RETURN false;
  END;

  INSERT INTO henvalt.mailersend_email_usage_reservations(
    tenant_id, delivery_request_id, reserved_at, state, updated_at
  ) VALUES (
    p_tenant_id, p_delivery_request_id, now(), 'RESERVED', now()
  )
  ON CONFLICT (tenant_id, delivery_request_id)
  DO UPDATE SET
    reserved_at = EXCLUDED.reserved_at,
    state = 'RESERVED',
    updated_at = now()
  WHERE henvalt.mailersend_email_usage_reservations.state = 'RELEASED';

  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.reserve_mailersend_email_usage_slot(uuid,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION henvalt.reserve_mailersend_email_usage_slot(uuid,uuid) FROM anon, authenticated, service_role;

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
    E'IF v_tenant IS NOT NULL THEN\n    PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant);\n  END IF;\n\n  IF v_tenant IS NOT NULL AND v_email IS NOT NULL\n     AND v_type IN (''activity.hard_bounced'', ''activity.unsubscribed'', ''activity.spam_complaint'', ''activity.suppressed'') THEN\n    PERFORM henvalt.lock_customer_communication_identity(v_tenant, v_email);\n  END IF;\n\n  IF v_tenant IS NOT NULL AND v_mid IS NOT NULL THEN'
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

  -- Production's legacy provider boundary is the token-returning RPC, not the
  -- staging-only mark_mailersend_provider_egress_started marker. Serialize before
  -- claiming the delivery row, then hold the customer row through the token return.
  v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'PRODUCTION_MAILERSEND_TOKEN_RPC_MISSING'; END IF;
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
    $anchor$  -- Lock order matches the strict Edge handoff: global -> tenant -> recipient.
  PERFORM pg_advisory_xact_lock_shared(
    hashtextextended('henvalt:mailer-send-global-eligibility', 0)
  );
  PERFORM pg_advisory_xact_lock_shared(
    hashtextextended('henvalt:mailer-send-tenant:' || p_tenant_id::text, 0)
  );

  SELECT lower(btrim(dr.recipient_reference)), dr.opportunity_id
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

  -- Atomically reserve one current monthly email slot after rechecking
  -- billing status, recovered-fee cap, and existing usage reservations.
  IF NOT henvalt.reserve_mailersend_email_usage_slot(
    p_tenant_id, p_delivery_request_id
  ) THEN
    RAISE EXCEPTION 'DELIVERY_MONTHLY_USAGE_RESERVATION_DENIED'
      USING ERRCODE = '42501';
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

  -- The allowlisted one-off test retry can reset provider_claimed_at. It must
  -- serialize on the same recipient key so it cannot reopen a claimed request
  -- while a session-locked provider handoff is in flight.
  v_oid := to_regprocedure('henvalt.prepare_one_off_test_delivery(uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ONE_OFF_PREPARE_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    E'BEGIN\n  IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id',
    E'BEGIN\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_allowed_recipient);\n\n  IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ONE_OFF_PREPARE_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  v_oid := to_regprocedure('henvalt.reauthorize_one_off_test_delivery(uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ONE_OFF_REAUTHORIZE_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    E'BEGIN\n  IF lower(btrim(COALESCE(p_recipient,''''))) <> v_allowed_recipient',
    E'BEGIN\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_allowed_recipient);\n\n  IF lower(btrim(COALESCE(p_recipient,''''))) <> v_allowed_recipient'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ONE_OFF_REAUTHORIZE_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Direct suppression RPC: acquire recipient identity before opportunity,
  -- delivery, intervention and sequence mutations.
  v_oid := to_regprocedure('henvalt.suppress_customer_recovery(uuid,uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SUPPRESS_CUSTOMER_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_rejected_deliveries integer := 0;',
    E'  v_rejected_deliveries integer := 0;\n  v_recipient_email text;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SUPPRESS_CUSTOMER_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    '  UPDATE henvalt.opportunities o',
    E'  SELECT lower(c.email) INTO v_recipient_email\n    FROM henvalt.customers c\n   WHERE c.id = p_customer_id AND c.tenant_id = p_tenant_id;\n  PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_recipient_email);\n\n  UPDATE henvalt.opportunities o');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_SUPPRESS_CUSTOMER_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Eligibility status changes can invalidate a currently queued delivery.
  v_oid := to_regprocedure('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_APPLY_ELIGIBILITY_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_updated integer;',
    E'  v_updated integer;\n  v_tenant_id uuid;\n  v_recipient_email text;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_APPLY_ELIGIBILITY_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    '  UPDATE henvalt.opportunities',
    E'  SELECT o.tenant_id, c.email INTO v_tenant_id, v_recipient_email\n    FROM henvalt.opportunities o\n    LEFT JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n   WHERE o.id = p_opportunity_id;\n  IF v_tenant_id IS NOT NULL THEN\n    PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_recipient_email);\n  END IF;\n\n  UPDATE henvalt.opportunities');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_APPLY_ELIGIBILITY_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Order projection can make an opportunity ineligible. Lock both the new
  -- order email and the previous order customer's email before insert/update.
  v_oid := to_regprocedure('henvalt.project_order_from_event(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ORDER_PROJECTION_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_existing uuid;',
    E'  v_existing uuid;\n  v_existing_email text;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ORDER_PROJECTION_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  IF v_existing IS NOT NULL THEN\n    UPDATE henvalt.orders',
    E'  SELECT lower(c.email) INTO v_existing_email\n    FROM henvalt.orders o\n    LEFT JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n   WHERE o.id = v_existing AND o.tenant_id = v_tenant_id;\n  PERFORM henvalt.lock_customer_communication_identity_pair(v_tenant_id, v_email, v_existing_email);\n\n  IF v_existing IS NOT NULL THEN\n    UPDATE henvalt.orders');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_ORDER_PROJECTION_LOCK_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  IF v_tenant_id IS NULL THEN\n    RAISE EXCEPTION ''Canonical event not found'';\n  END IF;',
    E'  IF v_tenant_id IS NULL THEN\n    RAISE EXCEPTION ''Canonical event not found'';\n  END IF;\n\n  -- Acquire tenant eligibility first; the recipient pair is locked after the\n  -- existing order email has been read, before the order mutation.\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_ORDER_PROJECTION_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Paid/confirmed order attribution stops active recovery. Serialize the
  -- customer before the sequence/intervention cancellation writes.
  v_oid := to_regprocedure('henvalt.stop_recovery_after_order(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STOP_RECOVERY_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_should_mark_recovered boolean := false;',
    E'  v_should_mark_recovered boolean := false;\n  v_recipient_email text;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STOP_RECOVERY_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  IF v_order_id IS NULL THEN\n    RETURN false;\n  END IF;',
    E'  IF v_order_id IS NULL THEN\n    RETURN false;\n  END IF;\n\n  SELECT lower(c.email) INTO v_recipient_email\n    FROM henvalt.orders o\n    JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n   WHERE o.id = v_order_id AND o.tenant_id = v_tenant_id;\n  PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_recipient_email);');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STOP_RECOVERY_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Deferred payment reconciliation can attach an order to a checkout and
  -- thereby suppress checkout recovery. Lock the recipient before that update.
  v_oid := to_regprocedure('henvalt.reconcile_deferred_payment_webhooks(integer)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_DEFERRED_PAYMENT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '      IF v_order.checkout_id IS NOT NULL THEN',
    E'      PERFORM henvalt.lock_customer_communication_identity(v_event.tenant_id, v_order.email);\n\n      IF v_order.checkout_id IS NOT NULL THEN');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_DEFERRED_PAYMENT_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Tenant-wide controls use an exclusive tenant key. The sender takes a shared
  -- session lock on this key while it performs the provider handoff.
  v_oid := to_regprocedure('henvalt.deactivate_shopify_connection_on_uninstall(uuid,text,uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_UNINSTALL_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    E'  update henvalt.shopify_connections',
    E'  PERFORM henvalt.lock_tenant_mailersend_egress(p_tenant_id);\n\n  update henvalt.shopify_connections');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_UNINSTALL_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  v_oid := to_regprocedure('henvalt.control_plane_update_app_preferences(text,text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_PREFERENCES_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    E'  select * into v_tenant from henvalt.tenants where id = v_conn.tenant_id and status = ''ACTIVE'' for update;',
    E'  PERFORM henvalt.lock_tenant_mailersend_egress(v_conn.tenant_id);\n  select * into v_tenant from henvalt.tenants where id = v_conn.tenant_id and status = ''ACTIVE'' for update;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_PREFERENCES_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Sender-profile mutation currently locks the tenant row. Resolve its id
  -- without a row lock, acquire the tenant key, then take the original row lock.
  v_oid := to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SENDER_PROFILE_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_tenant henvalt.tenants%ROWTYPE;',
    E'  v_tenant henvalt.tenants%ROWTYPE;\n  v_tenant_id uuid;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SENDER_PROFILE_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  SELECT t.* INTO v_tenant\n  FROM henvalt.shopify_connections sc JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status=''ACTIVE''\n  FOR UPDATE OF t;',
    E'  SELECT t.id INTO v_tenant_id\n  FROM henvalt.shopify_connections sc JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status=''ACTIVE'';\n  IF v_tenant_id IS NULL THEN RETURN jsonb_build_object(''updated'',false,''reason'',''active_shop_connection_not_found''); END IF;\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n\n  SELECT t.* INTO v_tenant\n  FROM henvalt.shopify_connections sc JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status=''ACTIVE''\n  FOR UPDATE OF t;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SENDER_PROFILE_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Provider credential and sender identity rotation must wait for in-flight
  -- sends so a committed configuration change cannot race the final handoff.
  v_oid := to_regprocedure('henvalt.configure_mailersend_provider(uuid,text,text,text,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_PROVIDER_CONFIG_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    ' perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||'':mailersend'',0));',
    ' perform henvalt.lock_tenant_mailersend_egress(p_tenant_id);' || E'\n' ||
    ' perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||'':mailersend'',0));');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_PROVIDER_CONFIG_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  v_oid := to_regprocedure('henvalt.configure_mailersend_global_provider(uuid,text,text,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_GLOBAL_PROVIDER_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text || '':mailersend-global'', 0));',
    '  perform henvalt.lock_tenant_mailersend_egress(p_tenant_id);' || E'\n' ||
    '  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text || '':mailersend-global'', 0));');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_GLOBAL_PROVIDER_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  v_oid := to_regprocedure('henvalt.control_plane_set_billing_status(text,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_BILLING_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    E'  UPDATE henvalt.billing_accounts',
    E'  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n\n  UPDATE henvalt.billing_accounts');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_BILLING_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- The public control-plane disconnect wrapper locks the connection row
  -- before calling uninstall. Acquire tenant egress lock before that row lock.
  v_oid := to_regprocedure('henvalt.control_plane_disconnect_shop(text,uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DISCONNECT_WRAPPER_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_connection record;',
    E'  v_connection record;\n  v_tenant_id uuid;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DISCONNECT_DECLARE_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  SELECT sc.id, sc.tenant_id, sc.active\n    INTO v_connection',
    E'  SELECT sc.tenant_id INTO v_tenant_id\n    FROM henvalt.shopify_connections sc\n   WHERE lower(sc.shop_domain) = v_shop\n   LIMIT 1;\n  IF v_tenant_id IS NULL THEN\n    RAISE EXCEPTION ''Shopify connection not found'' USING ERRCODE = ''P0002'';\n  END IF;\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n\n  SELECT sc.id, sc.tenant_id, sc.active\n    INTO v_connection');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DISCONNECT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Billing webhooks can change active/cancelled subscription state. Serialize
  -- that transition against the same tenant send-start boundary.
  v_oid := to_regprocedure('henvalt.control_plane_sync_billing_account(text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_BILLING_SYNC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    E'  IF v_tenant_id IS NULL THEN RAISE EXCEPTION ''No active HENVALT tenant for shop'' USING ERRCODE = ''42501''; END IF;',
    E'  IF v_tenant_id IS NULL THEN RAISE EXCEPTION ''No active HENVALT tenant for shop'' USING ERRCODE = ''42501''; END IF;\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_BILLING_SYNC_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Identity suggestions are not yet active sender identities, but the writer
  -- updates the tenant row and must preserve the same lock-before-row ordering.
  v_oid := to_regprocedure('henvalt.control_plane_store_shopify_identity_suggestion(text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_IDENTITY_SUGGESTION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    'DECLARE v_tenant henvalt.tenants%ROWTYPE;',
    'DECLARE v_tenant henvalt.tenants%ROWTYPE; v_tenant_id uuid;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_IDENTITY_SUGGESTION_DECLARE_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  SELECT t.* INTO v_tenant\n  FROM henvalt.shopify_connections sc\n  JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=lower(trim(p_shop_domain))\n    AND sc.active IS TRUE AND t.status=''ACTIVE''\n  FOR UPDATE OF t;',
    E'  SELECT t.id INTO v_tenant_id\n  FROM henvalt.shopify_connections sc\n  JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=lower(trim(p_shop_domain))\n    AND sc.active IS TRUE AND t.status=''ACTIVE'';\n  IF v_tenant_id IS NULL THEN\n    RETURN jsonb_build_object(''stored'',false,''reason'',''active_shop_connection_not_found'');\n  END IF;\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n  SELECT t.* INTO v_tenant\n  FROM henvalt.shopify_connections sc\n  JOIN henvalt.tenants t ON t.id=sc.tenant_id\n  WHERE lower(sc.shop_domain)=lower(trim(p_shop_domain))\n    AND sc.active IS TRUE AND t.status=''ACTIVE''\n  FOR UPDATE OF t;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_IDENTITY_SUGGESTION_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- The n8n pre-send authorization RPC locks and updates the delivery request.
  -- It must take the same recipient lock before FOR UPDATE to preserve lock order
  -- with the strict Edge Function's final token claim.
  v_oid := to_regprocedure('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_AUTHORIZE_DELIVERY_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    E'  SELECT * INTO v_request FROM henvalt.delivery_requests\n  WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id FOR UPDATE;',
    E'  PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, p_recipient);\n\n  SELECT * INTO v_request FROM henvalt.delivery_requests\n  WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id FOR UPDATE;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_AUTHORIZE_DELIVERY_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Shop-level privacy redaction deletes the tenant and cascades all delivery
  -- state. It must wait for any authorized provider handoff in that tenant.
  v_oid := to_regprocedure('henvalt.redact_shopify_shop_data(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SHOP_REDACTION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  delete from henvalt.tenants where id=v_tenant_id;',
    '  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);' || E'\n\n' ||
    '  delete from henvalt.tenants where id=v_tenant_id;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SHOP_REDACTION_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- The stale-intervention reaper can reopen a request for retry. Lock every
  -- affected recipient in deterministic tenant/email order before its UPDATE.
  v_oid := to_regprocedure('henvalt.recover_stale_interventions(integer)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STALE_INTERVENTION_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_count integer;',
    E'  v_count integer;\n  v_tenant_id uuid;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STALE_INTERVENTION_DECLARE_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    '  UPDATE henvalt.recovery_interventions ri',
    E'  FOR v_tenant_id IN\n    SELECT DISTINCT ri.tenant_id\n      FROM henvalt.recovery_interventions ri\n      JOIN henvalt.opportunities o ON o.id = ri.opportunity_id AND o.tenant_id = ri.tenant_id\n      JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n     WHERE ri.status = ''SENDING''\n       AND ri.updated_at < now() - make_interval(secs => p_stale_after_seconds)\n       AND NOT EXISTS (\n         SELECT 1 FROM henvalt.delivery_requests dr\n          WHERE dr.tenant_id = ri.tenant_id AND dr.intervention_id = ri.id AND dr.status <> ''PENDING''\n       )\n     ORDER BY ri.tenant_id\n  LOOP\n    PERFORM henvalt.lock_customer_communication_identity_set(\n      v_tenant_id,\n      ARRAY(\n        SELECT DISTINCT lower(c.email)\n          FROM henvalt.recovery_interventions ri\n          JOIN henvalt.opportunities o ON o.id = ri.opportunity_id AND o.tenant_id = ri.tenant_id\n          JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n         WHERE ri.tenant_id = v_tenant_id\n           AND ri.status = ''SENDING''\n           AND ri.updated_at < now() - make_interval(secs => p_stale_after_seconds)\n           AND NOT EXISTS (\n             SELECT 1 FROM henvalt.delivery_requests dr\n              WHERE dr.tenant_id = ri.tenant_id AND dr.intervention_id = ri.id AND dr.status <> ''PENDING''\n           )\n      )\n    );\n  END LOOP;\n\n  UPDATE henvalt.recovery_interventions ri');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_STALE_INTERVENTION_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Checkout upserts change the timestamp/token state used by the final
  -- abandoned-cart/checkout eligibility predicate.
  v_oid := to_regprocedure('henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_CHECKOUT_UPSERT_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    'INSERT INTO henvalt.checkouts (',
    'PERFORM henvalt.lock_tenant_mailersend_egress(p_tenant_id);' || E'\n\n' ||
    'INSERT INTO henvalt.checkouts (');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_CHECKOUT_UPSERT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Session alias binding affects browse-opportunity advancement checks.
  v_oid := to_regprocedure('henvalt.bind_session_alias(uuid,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SESSION_ALIAS_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  insert into henvalt.sessions (',
    '  PERFORM henvalt.lock_tenant_mailersend_egress(p_tenant_id);' || E'\n\n' ||
    '  insert into henvalt.sessions (');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_SESSION_ALIAS_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Product views feed get_browse_abandonment_candidates; page views also
  -- refresh session activity through resolve_identity. Cart additions and
  -- checkout starts advance recovery eligibility. Serialize all four inputs.
  v_oid := to_regprocedure('henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamp with time zone,numeric,character,jsonb,jsonb,text,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_CANONICAL_EVENT_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    'v_correlation := COALESCE(',
    E'IF p_source = ''SHOPIFY_WEB_PIXEL'' AND upper(p_event_type) IN (''PAGE_VIEWED'',''PRODUCT_VIEWED'',''PRODUCT_ADDED_TO_CART'',''CHECKOUT_STARTED'') THEN\n' ||
    '  PERFORM henvalt.lock_tenant_mailersend_egress(p_tenant_id);' || E'\n' ||
    'END IF;' || E'\n\n' ||
    'v_correlation := COALESCE(');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_CANONICAL_EVENT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Failure resolution can re-open an intervention for retry. It must wait for
  -- any in-flight provider handoff before changing the intervention lifecycle.
  v_oid := to_regprocedure('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_FAILURE_RESOLUTION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_intervention henvalt.recovery_interventions%ROWTYPE;',
    E'  v_intervention henvalt.recovery_interventions%ROWTYPE;\n  v_tenant_id uuid;\n  v_recipient_email text;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_FAILURE_RESOLUTION_DECLARE_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'  SELECT * INTO v_intervention\n    FROM henvalt.recovery_interventions\n   WHERE id = p_intervention_id\n   FOR UPDATE;',
    E'  SELECT ri.tenant_id, c.email INTO v_tenant_id, v_recipient_email\n    FROM henvalt.recovery_interventions ri\n    LEFT JOIN henvalt.opportunities o ON o.id = ri.opportunity_id AND o.tenant_id = ri.tenant_id\n    LEFT JOIN henvalt.customers c ON c.id = o.customer_id AND c.tenant_id = o.tenant_id\n   WHERE ri.id = p_intervention_id;\n\n  IF v_tenant_id IS NOT NULL THEN\n    PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_recipient_email);\n  END IF;\n\n  SELECT * INTO v_intervention\n    FROM henvalt.recovery_interventions\n   WHERE id = p_intervention_id\n   FOR UPDATE;');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'COMMUNICATION_GUARD_FAILURE_RESOLUTION_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Deferred payment reconciliation may project orders for multiple tenants.
  -- Pre-lock only the tenants in its bounded batch, in deterministic order,
  -- before taking webhook row locks; this avoids recipient/tenant lock inversion.
  v_oid := to_regprocedure('henvalt.reconcile_deferred_payment_webhooks(integer)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DEFERRED_RECONCILIATION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(v_definition,
    '  v_error text;',
    '  v_error text;' || E'\n' || '  v_tenant_id uuid;' || E'\n' || '  v_locked_tenant_ids uuid[] := ARRAY[]::uuid[];');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DEFERRED_RECONCILIATION_DECLARE_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'BEGIN\n  FOR v_event IN',
    E'BEGIN\n  FOR v_tenant_id IN\n    SELECT DISTINCT pending.tenant_id\n      FROM (\n        SELECT e.tenant_id\n          FROM henvalt.webhook_events e\n         WHERE e.topic = ''order_transactions/create''\n           AND e.processing_status = ''FAILED''\n           AND COALESCE((e.metadata->>''payment_reconciliation_pending'')::boolean, false) IS TRUE\n           AND COALESCE(NULLIF(e.metadata->>''payment_reconciliation_next_at'','''')::timestamptz, now()) <= now()\n         ORDER BY e.received_at ASC\n         LIMIT GREATEST(1, LEAST(COALESCE(p_limit,10),100))\n      ) pending\n     ORDER BY pending.tenant_id\n  LOOP\n    PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);
    v_locked_tenant_ids := array_append(v_locked_tenant_ids, v_tenant_id);\n  END LOOP;\n\n  FOR v_event IN');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DEFERRED_RECONCILIATION_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,
    E'       AND COALESCE(NULLIF(w.metadata->>''payment_reconciliation_next_at'','''')::timestamptz, now()) <= now()',
    E'       AND COALESCE(NULLIF(w.metadata->>''payment_reconciliation_next_at'','''')::timestamptz, now()) <= now()\n       AND w.tenant_id = ANY(v_locked_tenant_ids)');
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_TENANT_LOCK_DEFERRED_RECONCILIATION_FILTER_FAILED'; END IF;
  EXECUTE v_patched;

  -- Billing measurements feed the usage-cap check at final send authorization.
  -- Acquire tenant eligibility before the ledger row lock and before inserting
  -- the measurement so the send's tenant shared lock sees a committed total.
  v_oid := to_regprocedure('henvalt.measure_billing_entry(uuid,numeric)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_BILLING_MEASUREMENT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    E'  SELECT tenant_id, amount, currency, billable, created_at\n    INTO v_tenant_id, v_amount, v_currency, v_billable, v_created_at\n    FROM henvalt.revenue_ledger\n   WHERE id = p_ledger_entry_id\n   FOR UPDATE;',
    E'  SELECT tenant_id INTO v_tenant_id\n    FROM henvalt.revenue_ledger\n   WHERE id = p_ledger_entry_id;\n\n  IF v_tenant_id IS NULL THEN\n    RAISE EXCEPTION ''Ledger entry not found'';\n  END IF;\n\n  PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n\n  SELECT tenant_id, amount, currency, billable, created_at\n    INTO v_tenant_id, v_amount, v_currency, v_billable, v_created_at\n    FROM henvalt.revenue_ledger\n   WHERE id = p_ledger_entry_id\n   FOR UPDATE;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_BILLING_MEASUREMENT_TENANT_LOCK_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- Resolve or consume the reservation only after the provider result is
  -- persisted. Failed attempts release a slot only when no earlier billable
  -- attempt exists for the same request.
  v_oid := to_regprocedure('henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_RESULT_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := regexp_replace(
    v_definition,
    '(IF p_state IS NULL THEN)',
    E'SELECT tenant_id INTO v_tenant_id\n    FROM henvalt.delivery_requests\n   WHERE id = p_delivery_request_id;\n\n  IF v_tenant_id IS NOT NULL THEN\n    PERFORM henvalt.lock_tenant_mailersend_egress(v_tenant_id);\n    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(''henvalt:mailer-send-usage-reservation:'' || v_tenant_id::text, 0));\n  END IF;\n\n\\1',
    'n'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_RESULT_LOCK_PATCH_FAILED'; END IF;
  v_definition := v_patched;
  v_patched := replace(
    v_definition,
    'RETURNING id INTO v_attempt_id;',
    E'RETURNING id INTO v_attempt_id;\n\n  UPDATE henvalt.mailersend_email_usage_reservations r\n     SET state = CASE\n       WHEN p_state IN (''ACCEPTED'',''DELIVERED'',''UNKNOWN'')
         OR (
           p_state IN (''FAILED'',''REJECTED'')
           AND (
             p_provider_message_id IS NOT NULL
             OR upper(COALESCE(p_error_class,'''')) IN (
               ''ACTIVITY_HARD_BOUNCED'',
               ''ACTIVITY_SOFT_BOUNCED''
             )
           )
         ) THEN ''CONSUMED''
       WHEN p_state IN (''FAILED'',''REJECTED'')
         AND NOT EXISTS (
           SELECT 1
             FROM henvalt.email_usage_measurements eum
             JOIN henvalt.delivery_attempts da ON da.id = eum.delivery_attempt_id
            WHERE da.tenant_id = v_tenant_id
              AND da.delivery_request_id = p_delivery_request_id
         ) THEN ''RELEASED''
       ELSE r.state\n     END,\n         updated_at = now()\n   WHERE r.tenant_id = v_tenant_id\n     AND r.delivery_request_id = p_delivery_request_id\n     AND r.state IN (''RESERVED'',''CONSUMED'');'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_RESULT_PATCH_FAILED'; END IF;
  EXECUTE v_patched;

  -- A provider delivery/bounce webhook can call record_delivery_result after
  -- the initial accepted response. It is a status update for the same send,
  -- not another billable email. Count at most one billable unit per request.
  v_oid := to_regprocedure('henvalt.measure_email_usage_after_attempt()');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_EMAIL_USAGE_TRIGGER_FUNCTION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_patched := replace(
    v_definition,
    E'  IF NEW.state NOT IN (''ACCEPTED'',''DELIVERED'',''UNKNOWN'') THEN\n    RETURN NEW;\n  END IF;',
    E'  IF NEW.state NOT IN (''ACCEPTED'',''DELIVERED'',''UNKNOWN'') THEN\n    RETURN NEW;\n  END IF;\n\n  IF EXISTS (\n    SELECT 1\n      FROM henvalt.email_usage_measurements eum\n      JOIN henvalt.delivery_attempts da\n        ON da.id = eum.delivery_attempt_id\n       AND da.tenant_id = eum.tenant_id\n     WHERE da.tenant_id = NEW.tenant_id\n       AND da.delivery_request_id = NEW.delivery_request_id\n  ) THEN\n    RETURN NEW;\n  END IF;'
  );
  IF v_patched = v_definition THEN RAISE EXCEPTION 'MAILERSEND_EMAIL_USAGE_PER_REQUEST_DEDUPE_PATCH_FAILED'; END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
