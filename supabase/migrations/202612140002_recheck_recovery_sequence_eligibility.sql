-- Reuse deployed evaluator and create_recovery_sequence signatures, including replay-fenced callers.
-- Depends on 202611260007-10 lineage and existing provider-send interlock.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.evaluate_eligibility(p_opportunity_id uuid)
 RETURNS henvalt.opportunity_status
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_customer henvalt.customers%ROWTYPE;
  v_existing_active integer;
BEGIN
  SELECT * INTO v_opportunity
  FROM henvalt.opportunities
  WHERE id = p_opportunity_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Opportunity not found: %', p_opportunity_id;
  END IF;

  -- Unknown historical ownership, inactive tenant/connection, and missing
  -- current permission all fail closed. No tenant-only fallback is permitted.
  IF v_opportunity.shopify_connection_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM henvalt.shopify_connections sc
       JOIN henvalt.tenants t ON t.id=sc.tenant_id
       WHERE sc.id=v_opportunity.shopify_connection_id
         AND sc.tenant_id=v_opportunity.tenant_id
         AND sc.active IS TRUE AND sc.reauth_required_at IS NULL
         AND t.status='ACTIVE'
         AND t.settings #>> '{henvalt_app,recoveryEnabled}'='true'
         AND EXISTS (
           SELECT 1 FROM jsonb_array_elements(CASE
             WHEN jsonb_typeof(t.settings #> '{henvalt_app,recovery,flows}')='array'
             THEN t.settings #> '{henvalt_app,recovery,flows}' ELSE '[]'::jsonb END) flow
           WHERE flow->>'enabled'='true' AND flow->>'eventType'=CASE v_opportunity.opportunity_type::text
             WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout'
             WHEN 'ABANDONED_CART' THEN 'abandoned_cart'
             WHEN 'BROWSE_ABANDONMENT' THEN 'browse_abandonment'
             WHEN 'PAYMENT_FAILURE' THEN 'payment_failure'
             WHEN 'PAYMENT_DECLINED' THEN 'payment_failure'
             ELSE NULL END
         )
     )
     OR henvalt.provider_sending_is_enabled() IS NOT TRUE THEN
    RETURN 'INELIGIBLE';
  END IF;

  IF v_opportunity.source_event_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM henvalt.canonical_events ce
    WHERE ce.id=v_opportunity.source_event_id
      AND ce.tenant_id=v_opportunity.tenant_id
      AND ce.shopify_connection_id=v_opportunity.shopify_connection_id
  ) THEN RETURN 'INELIGIBLE'; END IF;

  IF v_opportunity.checkout_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM henvalt.checkouts ck
    WHERE ck.id=v_opportunity.checkout_id
      AND ck.tenant_id=v_opportunity.tenant_id
      AND ck.shopify_connection_id=v_opportunity.shopify_connection_id
  ) THEN RETURN 'INELIGIBLE'; END IF;

  IF v_opportunity.opportunity_type::text='ABANDONED_CHECKOUT'
     AND v_opportunity.checkout_id IS NULL THEN RETURN 'INELIGIBLE'; END IF;

  IF v_opportunity.value_at_risk IS NULL
     OR v_opportunity.value_at_risk::text IN ('NaN','Infinity','-Infinity')
     OR v_opportunity.value_at_risk <= 0 THEN
    RETURN 'INELIGIBLE';
  END IF;

  IF v_opportunity.expires_at IS NULL OR v_opportunity.expires_at <= clock_timestamp() THEN
    RETURN 'EXPIRED';
  END IF;

  IF v_opportunity.status IN ('RECOVERED', 'CLOSED', 'EXPIRED', 'SUPPRESSED') THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF v_opportunity.checkout_id IS NOT NULL AND EXISTS (
    SELECT 1
    FROM henvalt.orders o
    WHERE o.tenant_id = v_opportunity.tenant_id
      AND o.shopify_connection_id = v_opportunity.shopify_connection_id
      AND o.checkout_id = v_opportunity.checkout_id
      AND (
        v_opportunity.opportunity_type::text IN (
          'ABANDONED_CHECKOUT', 'ABANDONED_CART', 'BROWSE_ABANDONMENT'
        )
        OR o.cancelled_at IS NOT NULL
        OR lower(COALESCE(o.financial_status, '')) IN (
          'paid', 'refunded', 'partially_refunded', 'voided'
        )
      )
  ) THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM henvalt.recovery_sequences rs
    WHERE rs.tenant_id = v_opportunity.tenant_id
      AND rs.opportunity_id = v_opportunity.id
      AND rs.status IN ('RECOVERED', 'CANCELLED', 'EXPIRED', 'NOT_RECOVERED')
  ) THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF v_opportunity.customer_id IS NULL THEN
    RETURN 'INELIGIBLE';
  END IF;

  SELECT * INTO v_customer
  FROM henvalt.customers
  WHERE id = v_opportunity.customer_id
    AND tenant_id = v_opportunity.tenant_id
    AND shopify_connection_id = v_opportunity.shopify_connection_id;

  IF NOT FOUND OR v_customer.email_consent IS NOT TRUE THEN
    RETURN 'INELIGIBLE';
  END IF;

  IF NOT COALESCE(
    (henvalt.evaluate_opportunity_communication_eligibility(
      v_opportunity.tenant_id, v_opportunity.id
    )->>'allowed')::boolean,
    false
  ) THEN
    RETURN 'INELIGIBLE';
  END IF;

  SELECT count(*) INTO v_existing_active
  FROM henvalt.recovery_sequences rs
  JOIN henvalt.opportunities o ON o.id = rs.opportunity_id AND o.tenant_id=rs.tenant_id
  WHERE rs.tenant_id = v_opportunity.tenant_id
    AND o.customer_id = v_opportunity.customer_id
    AND o.shopify_connection_id = v_opportunity.shopify_connection_id
    AND o.id <> v_opportunity.id
    AND rs.status IN ('SCHEDULED', 'ACTIVE', 'PAUSED');

  IF v_existing_active > 0 THEN
    RETURN 'SUPPRESSED';
  END IF;

  RETURN 'ELIGIBLE';
END;
$function$;
CREATE OR REPLACE FUNCTION henvalt.create_recovery_sequence(p_opportunity_id uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,henvalt,pg_temp
AS $fn$
DECLARE
  v_before henvalt.opportunities%ROWTYPE;
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_sequence henvalt.recovery_sequences%ROWTYPE;
  v_id uuid;
BEGIN
  SELECT * INTO v_before FROM henvalt.opportunities WHERE id=p_opportunity_id;
  IF NOT FOUND OR v_before.customer_id IS NULL OR v_before.shopify_connection_id IS NULL THEN
    RAISE EXCEPTION 'RECOVERY_OPPORTUNITY_IDENTITY_REQUIRED' USING ERRCODE='23514';
  END IF;

  -- Serialize creation for the same customer even when workers use different
  -- opportunity IDs. Read current eligibility only after acquiring locks.
  PERFORM 1 FROM henvalt.customers c
    WHERE c.id=v_before.customer_id AND c.tenant_id=v_before.tenant_id
      AND c.shopify_connection_id=v_before.shopify_connection_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'RECOVERY_CUSTOMER_SCOPE_MISMATCH' USING ERRCODE='23514'; END IF;

  SELECT * INTO v_opportunity FROM henvalt.opportunities WHERE id=p_opportunity_id FOR UPDATE;
  IF NOT FOUND OR v_opportunity.customer_id IS DISTINCT FROM v_before.customer_id
    OR v_opportunity.tenant_id IS DISTINCT FROM v_before.tenant_id
    OR v_opportunity.shopify_connection_id IS DISTINCT FROM v_before.shopify_connection_id THEN
    RAISE EXCEPTION 'RECOVERY_OPPORTUNITY_SCOPE_CHANGED' USING ERRCODE='40001';
  END IF;

  -- Use the existing interlock and evaluation; a stored ELIGIBLE flag is not
  -- a reusable authorization. Locking the interlock protects creation, not HTTP.
  PERFORM henvalt.assert_provider_sending_enabled();
  IF v_opportunity.status IS DISTINCT FROM 'ELIGIBLE'::henvalt.opportunity_status
     OR henvalt.evaluate_eligibility(p_opportunity_id) IS DISTINCT FROM 'ELIGIBLE'::henvalt.opportunity_status THEN
    RAISE EXCEPTION 'RECOVERY_OPPORTUNITY_NOT_CURRENTLY_ELIGIBLE' USING ERRCODE='23514';
  END IF;

  SELECT * INTO v_sequence FROM henvalt.recovery_sequences
    WHERE tenant_id=v_opportunity.tenant_id AND opportunity_id=p_opportunity_id FOR UPDATE;
  IF FOUND THEN
    IF v_sequence.shopify_connection_id IS DISTINCT FROM v_opportunity.shopify_connection_id
       OR v_sequence.status NOT IN ('SCHEDULED','ACTIVE') THEN
      RAISE EXCEPTION 'RECOVERY_SEQUENCE_NOT_ACTIVE_OR_SCOPE_MISMATCH' USING ERRCODE='23514';
    END IF;
    RETURN v_sequence.id;
  END IF;

  INSERT INTO henvalt.recovery_sequences(tenant_id,shopify_connection_id,opportunity_id,status,started_at)
    VALUES(v_opportunity.tenant_id,v_opportunity.shopify_connection_id,p_opportunity_id,'ACTIVE',clock_timestamp())
    ON CONFLICT (tenant_id,opportunity_id) DO NOTHING RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- A writer outside the normal RPC may have won the existing unique key.
    SELECT * INTO v_sequence FROM henvalt.recovery_sequences
      WHERE tenant_id=v_opportunity.tenant_id AND opportunity_id=p_opportunity_id FOR UPDATE;
    IF NOT FOUND OR v_sequence.shopify_connection_id IS DISTINCT FROM v_opportunity.shopify_connection_id
      OR v_sequence.status NOT IN ('ACTIVE','SCHEDULED') THEN
      RAISE EXCEPTION 'RECOVERY_SEQUENCE_CONFLICT' USING ERRCODE='40001';
    END IF;
    v_id:=v_sequence.id;
  END IF;
  RETURN v_id;
END;
$fn$;

REVOKE ALL ON FUNCTION henvalt.evaluate_eligibility(uuid),henvalt.create_recovery_sequence(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.evaluate_eligibility(uuid),henvalt.create_recovery_sequence(uuid) TO service_role;
COMMIT;
