-- Exact Shopify connection authorization for provider-send eligibility.
-- Depends on lineage columns and parent-link triggers from migrations
-- 202611260005 through 202611260010. Unscoped legacy rows fail closed.

CREATE OR REPLACE FUNCTION henvalt.authorize_delivery_request(p_tenant_id uuid, p_delivery_request_id uuid, p_intervention_id uuid, p_recovery_id uuid, p_opportunity_id uuid, p_recipient text, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_tenant_status henvalt.tenant_status;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_sequence henvalt.recovery_sequences%ROWTYPE;
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_customer henvalt.customers%ROWTYPE;
  v_request henvalt.delivery_requests%ROWTYPE;
  v_message henvalt.messages%ROWTYPE;
  v_identity henvalt.sending_identities%ROWTYPE;
  v_shop_connection henvalt.shopify_connections%ROWTYPE;
  v_checkout henvalt.checkouts%ROWTYPE;
  v_provider_active boolean := false;
  v_app_settings jsonb;
  v_flow_type text;
  v_cart_activity_at timestamptz;
  v_cart_token text;
BEGIN
  SELECT status INTO v_tenant_status FROM henvalt.tenants WHERE id = p_tenant_id;
  IF NOT FOUND OR v_tenant_status <> 'ACTIVE' THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'TENANT_INACTIVE');
  END IF;

  SELECT * INTO v_request FROM henvalt.delivery_requests
  WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('can_send', false, 'reason', 'DELIVERY_REQUEST_NOT_FOUND'); END IF;

  IF v_request.intervention_id <> p_intervention_id OR v_request.recovery_id <> p_recovery_id
     OR v_request.opportunity_id <> p_opportunity_id OR v_request.channel <> 'EMAIL'
     OR v_request.recipient_reference IS DISTINCT FROM p_recipient
     OR v_request.idempotency_key IS DISTINCT FROM p_idempotency_key THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'DELIVERY_REQUEST_MISMATCH');
  END IF;
  IF v_request.status <> 'PENDING' THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'REQUEST_NOT_PENDING', 'request_status', v_request.status);
  END IF;
  IF v_request.scheduled_at IS NOT NULL AND v_request.scheduled_at > now() THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'DELIVERY_NOT_DUE');
  END IF;

  -- No fallback to tenant or shop-domain matching: historical unscoped rows fail closed.
  IF v_request.shopify_connection_id IS NULL THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_SCOPE_MISSING');
  END IF;
  SELECT * INTO v_shop_connection FROM henvalt.shopify_connections
   WHERE id = v_request.shopify_connection_id AND tenant_id = p_tenant_id AND active IS TRUE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
  END IF;

  SELECT * INTO v_intervention FROM henvalt.recovery_interventions
  WHERE id = p_intervention_id AND tenant_id = p_tenant_id;
  IF NOT FOUND OR v_intervention.status <> 'SENDING' OR v_intervention.channel <> 'EMAIL'
     OR (v_intervention.scheduled_at IS NOT NULL AND v_intervention.scheduled_at > now()) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'INTERVENTION_NOT_SENDABLE');
  END IF;
  IF v_intervention.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
     OR v_intervention.opportunity_id IS DISTINCT FROM p_opportunity_id
     OR v_intervention.sequence_id IS DISTINCT FROM p_recovery_id THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'INTERVENTION_CONNECTION_OR_OPPORTUNITY_MISMATCH');
  END IF;

  SELECT * INTO v_sequence FROM henvalt.recovery_sequences
  WHERE id = p_recovery_id AND tenant_id = p_tenant_id;
  IF NOT FOUND OR v_sequence.status NOT IN ('SCHEDULED','ACTIVE') THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'RECOVERY_NOT_ACTIVE');
  END IF;
  IF v_sequence.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
     OR v_sequence.opportunity_id IS DISTINCT FROM p_opportunity_id THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'RECOVERY_CONNECTION_OR_OPPORTUNITY_MISMATCH');
  END IF;

  SELECT * INTO v_opportunity FROM henvalt.opportunities
  WHERE id = p_opportunity_id AND tenant_id = p_tenant_id;
  IF NOT FOUND OR v_opportunity.status <> 'ELIGIBLE' THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'OPPORTUNITY_NOT_ELIGIBLE');
  END IF;
  IF v_opportunity.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
     OR lower(COALESCE(v_opportunity.metadata->>'shop_domain','')) <> lower(v_shop_connection.shop_domain) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'OPPORTUNITY_CONNECTION_MISMATCH');
  END IF;

  SELECT COALESCE(settings->'henvalt_app', '{}'::jsonb) INTO v_app_settings
  FROM henvalt.tenants WHERE id = p_tenant_id;
  IF COALESCE((v_app_settings->>'recoveryEnabled')::boolean, false) IS NOT TRUE THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'RECOVERY_DISABLED');
  END IF;

  v_flow_type := CASE v_opportunity.opportunity_type::text
    WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout'
    WHEN 'ABANDONED_CART' THEN 'abandoned_cart'
    WHEN 'BROWSE_ABANDONMENT' THEN 'browse_abandonment'
    WHEN 'PAYMENT_FAILURE' THEN 'payment_failure'
    WHEN 'PAYMENT_DECLINED' THEN 'payment_failure'
    ELSE NULL
  END;
  IF v_flow_type IS NULL OR NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(COALESCE(v_app_settings #> '{recovery,flows}', '[]'::jsonb)) AS flow
    WHERE flow->>'eventType' = v_flow_type
      AND COALESCE((flow->>'enabled')::boolean, false) IS TRUE
  ) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'RECOVERY_FLOW_DISABLED');
  END IF;

  IF v_opportunity.opportunity_type::text = 'BROWSE_ABANDONMENT' THEN
    IF v_opportunity.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
       OR v_shop_connection.id IS DISTINCT FROM v_request.shopify_connection_id THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
    END IF;
    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id AND o.customer_id = v_opportunity.customer_id
        AND o.shopify_connection_id IS NULL
        AND o.ordered_at >= v_opportunity.created_at
        AND lower(COALESCE(o.financial_status,'')) = 'paid' AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'UNSCOPED_ORDER_REQUIRES_REVIEW');
    END IF;
    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id AND o.shopify_connection_id = v_request.shopify_connection_id
        AND o.customer_id = v_opportunity.customer_id
        AND o.ordered_at >= v_opportunity.created_at
        AND lower(COALESCE(o.financial_status,'')) = 'paid' AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CUSTOMER_ALREADY_CONVERTED');
    END IF;

    IF henvalt.browse_opportunity_advanced(
      v_opportunity.tenant_id,
      v_opportunity.metadata->>'session_reference',
      v_opportunity.source_event_id,
      NULLIF(v_opportunity.metadata->>'last_activity_at','')::timestamptz
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'BROWSE_SESSION_ADVANCED');
    END IF;

  ELSIF v_opportunity.opportunity_type::text = 'ABANDONED_CART' THEN
    v_cart_activity_at := COALESCE(
      NULLIF(v_opportunity.metadata->>'last_activity_at','')::timestamptz,
      v_opportunity.created_at
    );
    v_cart_token := NULLIF(v_opportunity.metadata->>'cart_token','');

    IF v_opportunity.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
       OR v_shop_connection.id IS DISTINCT FROM v_request.shopify_connection_id
       OR NULLIF(v_opportunity.metadata->>'shop_domain','') IS NULL
       OR lower(v_opportunity.metadata->>'shop_domain') <> lower(v_shop_connection.shop_domain) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
    END IF;

    IF v_opportunity.customer_id IS NULL THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CUSTOMER_NOT_RESOLVED');
    END IF;

    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id AND o.customer_id = v_opportunity.customer_id
        AND o.shopify_connection_id IS NULL
        AND o.ordered_at >= v_cart_activity_at
        AND lower(COALESCE(o.financial_status,'')) = 'paid'
        AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'UNSCOPED_ORDER_REQUIRES_REVIEW');
    END IF;

    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id
        AND o.shopify_connection_id = v_request.shopify_connection_id
        AND o.customer_id = v_opportunity.customer_id
        AND o.ordered_at >= v_cart_activity_at
        AND lower(COALESCE(o.financial_status,'')) = 'paid'
        AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CART_ALREADY_CONVERTED');
    END IF;

    IF v_cart_token IS NOT NULL AND EXISTS (
      SELECT 1 FROM henvalt.checkouts ck
      WHERE ck.tenant_id = p_tenant_id
        AND ck.shopify_connection_id IS NULL
        AND ck.customer_id = v_opportunity.customer_id
        AND ck.updated_at >= v_cart_activity_at
        AND ck.metadata->>'cart_token' = v_cart_token
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'UNSCOPED_CHECKOUT_REQUIRES_REVIEW');
    END IF;

    IF v_cart_token IS NOT NULL AND EXISTS (
      SELECT 1 FROM henvalt.checkouts ck
      WHERE ck.tenant_id = p_tenant_id
        AND ck.shopify_connection_id = v_request.shopify_connection_id
        AND ck.customer_id = v_opportunity.customer_id
        AND ck.updated_at >= v_cart_activity_at
        AND ck.metadata->>'cart_token' = v_cart_token
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CART_ADVANCED_TO_CHECKOUT');
    END IF;

  ELSE
    IF v_opportunity.checkout_id IS NULL THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
    END IF;
    SELECT * INTO v_checkout FROM henvalt.checkouts ck
     WHERE ck.id = v_opportunity.checkout_id AND ck.tenant_id = p_tenant_id;
    IF NOT FOUND OR v_checkout.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
    END IF;
    -- The checkout and opportunity must resolve to the same customer.
    -- Connection equality alone is insufficient: two customers can exist in one store.
    IF v_checkout.customer_id IS NOT NULL
       AND v_checkout.customer_id IS DISTINCT FROM v_opportunity.customer_id THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CHECKOUT_CUSTOMER_MISMATCH');
    END IF;
    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id AND o.checkout_id = v_opportunity.checkout_id
        AND o.shopify_connection_id IS NULL
        AND lower(COALESCE(o.financial_status,'')) = 'paid' AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'UNSCOPED_ORDER_REQUIRES_REVIEW');
    END IF;
    IF EXISTS (
      SELECT 1 FROM henvalt.orders o
      WHERE o.tenant_id = p_tenant_id AND o.shopify_connection_id = v_request.shopify_connection_id
        AND o.checkout_id = v_opportunity.checkout_id
        AND lower(COALESCE(o.financial_status,'')) = 'paid' AND o.cancelled_at IS NULL
    ) THEN
      RETURN jsonb_build_object('can_send', false, 'reason', 'CHECKOUT_ALREADY_CONVERTED');
    END IF;
  END IF;

  IF v_opportunity.customer_id IS NULL THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'CUSTOMER_NOT_RESOLVED');
  END IF;
  SELECT * INTO v_customer FROM henvalt.customers
  WHERE id = v_opportunity.customer_id AND tenant_id = p_tenant_id;
  IF NOT FOUND OR v_customer.shopify_connection_id IS DISTINCT FROM v_request.shopify_connection_id
     OR lower(COALESCE(v_customer.email, '')) <> lower(COALESCE(p_recipient, ''))
     OR NOT COALESCE((henvalt.evaluate_opportunity_communication_eligibility(p_tenant_id, v_opportunity.id)->>'allowed')::boolean, false) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'EMAIL_CONSENT_OR_RECIPIENT_INVALID');
  END IF;

  IF EXISTS (
    SELECT 1 FROM henvalt.email_suppressions es
    WHERE es.tenant_id = p_tenant_id AND es.active IS TRUE
      AND (es.customer_id = v_customer.id OR lower(es.email_normalized) = lower(p_recipient))
  ) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'EMAIL_SUPPRESSED');
  END IF;

  SELECT * INTO v_message FROM henvalt.messages
  WHERE id = v_request.message_reference AND tenant_id = p_tenant_id AND intervention_id = p_intervention_id;
  IF NOT FOUND OR v_message.recipient IS DISTINCT FROM p_recipient
     OR NULLIF(btrim(v_message.subject), '') IS NULL OR NULLIF(btrim(v_message.body), '') IS NULL THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'MESSAGE_NOT_READY');
  END IF;
  IF NULLIF(btrim(v_message.metadata->>'unsubscribe_url'), '') IS NULL THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'UNSUBSCRIBE_LINK_MISSING');
  END IF;
  IF position(v_message.metadata->>'unsubscribe_url' in v_message.body)=0 THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'UNSUBSCRIBE_LINK_NOT_IN_MESSAGE');
  END IF;

  SELECT * INTO v_identity FROM henvalt.sending_identities
  WHERE tenant_id = p_tenant_id AND channel = 'EMAIL' AND active IS TRUE
    AND NULLIF(btrim(sender_reference), '') IS NOT NULL
  ORDER BY created_at DESC LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('can_send', false, 'reason', 'SENDER_IDENTITY_NOT_CONFIGURED'); END IF;
  IF v_identity.sender_reference !~* '^[A-Z0-9.!#$%&''*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?)+$' THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'SENDER_IDENTITY_INVALID');
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM henvalt.provider_configs pc
    WHERE pc.id = v_identity.provider_config_id AND pc.tenant_id = p_tenant_id
      AND pc.channel = 'EMAIL' AND pc.active IS TRUE
      AND lower(pc.provider) = lower(v_identity.provider)
      AND pc.credentials_secret_ref IS NOT NULL
  ) INTO v_provider_active;
  IF NOT v_provider_active THEN RETURN jsonb_build_object('can_send', false, 'reason', 'EMAIL_PROVIDER_NOT_CONFIGURED'); END IF;
  IF lower(COALESCE(v_request.provider, '')) <> lower(v_identity.provider) THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'DELIVERY_PROVIDER_MISMATCH');
  END IF;
  IF v_identity.delivery_mode <> 'HENVALT_MANAGED' OR v_request.delivery_mode <> v_identity.delivery_mode THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'UNSUPPORTED_DELIVERY_MODE');
  END IF;
  IF lower(v_identity.provider) <> 'mailersend' THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'UNSUPPORTED_EMAIL_PROVIDER');
  END IF;

  UPDATE henvalt.delivery_requests SET status = 'UNKNOWN', updated_at = now()
  WHERE id = v_request.id AND tenant_id = p_tenant_id AND status = 'PENDING'
  RETURNING * INTO v_request;
  IF NOT FOUND THEN RETURN jsonb_build_object('can_send', false, 'reason', 'REQUEST_CLAIM_LOST'); END IF;

  INSERT INTO henvalt.audit_log (
    tenant_id, event_name, entity_type, entity_id, correlation_id,
    actor_type, actor_reference, payload
  ) VALUES (
    p_tenant_id, 'delivery_provider_attempt_claimed', 'delivery_request',
    v_request.id, v_intervention.correlation_id, 'system', 'HENVALT_DELIVERY',
    jsonb_build_object('provider', v_identity.provider, 'pre_send_state', 'UNKNOWN')
  );

  RETURN jsonb_build_object(
    'can_send', true, 'reason', 'AUTHORIZED', 'delivery_request_id', v_request.id,
    'from_email', v_identity.sender_reference,
    'from_name', COALESCE(
      NULLIF((SELECT CASE WHEN COALESCE((settings #>> '{messaging_compliance,sender_profile,merchant_confirmed}')::boolean, false)
        THEN settings #>> '{messaging_compliance,sender_profile,legal_business_name}' END
        FROM henvalt.tenants WHERE id = p_tenant_id), ''),
      NULLIF((SELECT settings #>> '{messaging_compliance,sender_profile_suggestion,shop_name}'
              FROM henvalt.tenants WHERE id = p_tenant_id), ''),
      NULLIF(v_identity.metadata->>'from_name', ''), 'HENVALT'
    ),
    'reply_to', NULLIF(v_identity.metadata->>'reply_to', ''),
    'to', v_message.recipient, 'subject', v_message.subject,
    'html_body', henvalt.render_sender_identity_footer(p_tenant_id, v_message.body),
    'text_body', henvalt.render_email_plain_text(henvalt.render_sender_identity_footer(p_tenant_id, v_message.body)), 'provider', v_identity.provider,
    'delivery_mode', v_identity.delivery_mode,
    'tracking_token', v_request.tracking_token,
    'unsubscribe_url', v_message.metadata->>'unsubscribe_url'
  );
END;
$function$;
