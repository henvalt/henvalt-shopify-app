BEGIN;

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
  v_sender_envelope jsonb;
  v_sender_envelope_sha256 text;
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

  v_sender_envelope := henvalt.build_mailersend_delivery_envelope(
    p_tenant_id, v_request.id
  );
  IF v_sender_envelope IS NULL THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'CONNECTION_SENDER_ROUTE_NOT_CONFIGURED');
  END IF;

  SELECT * INTO v_identity
    FROM henvalt.sending_identities
   WHERE id = (v_sender_envelope->>'sending_identity_id')::uuid
     AND tenant_id = p_tenant_id
     AND shopify_connection_id = v_shop_connection.id
     AND active IS TRUE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'CONNECTION_SENDER_IDENTITY_STALE');
  END IF;

  IF lower(v_sender_envelope->>'provider') <> lower(v_request.provider)
     OR v_sender_envelope->>'delivery_mode' <> v_request.delivery_mode::text THEN
    RETURN jsonb_build_object('can_send', false, 'reason', 'CONNECTION_SENDER_ROUTE_MISMATCH');
  END IF;

  v_sender_envelope_sha256 := encode(
    extensions.digest(convert_to(v_sender_envelope::text, 'UTF8'), 'sha256'),
    'hex'
  );

  UPDATE henvalt.delivery_requests
     SET status = 'PENDING',
         sender_identity_id = (v_sender_envelope->>'sending_identity_id')::uuid,
         sender_profile_id = (v_sender_envelope->>'sender_profile_id')::uuid,
         sender_profile_version = (v_sender_envelope->>'sender_profile_version')::bigint,
         sender_envelope_sha256 = v_sender_envelope_sha256,
         updated_at = now()
   WHERE id = v_request.id AND tenant_id = p_tenant_id AND status = 'PENDING'
  RETURNING * INTO v_request;
  IF NOT FOUND THEN RETURN jsonb_build_object('can_send', false, 'reason', 'REQUEST_CLAIM_LOST'); END IF;

  INSERT INTO henvalt.audit_log (
    tenant_id, event_name, entity_type, entity_id, correlation_id,
    actor_type, actor_reference, payload
  ) VALUES (
    p_tenant_id, 'delivery_provider_attempt_claimed', 'delivery_request',
    v_request.id, v_intervention.correlation_id, 'system', 'HENVALT_DELIVERY',
    jsonb_build_object(
      'provider', v_identity.provider,
      'pre_send_state', 'PENDING',
      'shopify_connection_id', v_shop_connection.id,
      'sender_identity_id', v_request.sender_identity_id,
      'sender_profile_id', v_request.sender_profile_id,
      'sender_profile_version', v_request.sender_profile_version,
      'sender_envelope_sha256', v_request.sender_envelope_sha256
    )
  );

  RETURN jsonb_build_object(
    'can_send', true,
    'reason', 'AUTHORIZED',
    'delivery_request_id', v_request.id,
    'shopify_connection_id', v_shop_connection.id,
    'shop_domain', v_shop_connection.shop_domain,
    'from_email', v_sender_envelope->>'from_email',
    'from_name', v_sender_envelope->>'from_name',
    'reply_to', v_sender_envelope->>'reply_to',
    'to', v_sender_envelope->>'to',
    'subject', v_sender_envelope->>'subject',
    'html_body', v_sender_envelope->>'html_body',
    'text_body', v_sender_envelope->>'text_body',
    'sender_identity_id', v_request.sender_identity_id,
    'sender_profile_id', v_request.sender_profile_id,
    'sender_profile_version', v_request.sender_profile_version,
    'provider_config_id', v_sender_envelope->>'provider_config_id',
    'sender_envelope_sha256', v_request.sender_envelope_sha256,
    'provider', v_sender_envelope->>'provider',
    'delivery_mode', v_sender_envelope->>'delivery_mode',
    'tracking_token', v_request.tracking_token,
    'unsubscribe_url', v_message.metadata->>'unsubscribe_url'
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_envelope(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_to text,
  p_from_email text,
  p_from_name text,
  p_reply_to text,
  p_subject text,
  p_html_body text,
  p_text_body text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
  WITH selected_identity AS (
    SELECT
      dr.recipient_reference,
      dr.shopify_connection_id,
      dr.sender_identity_id,
      dr.sender_profile_id,
      dr.sender_profile_version,
      dr.sender_envelope_sha256,
      henvalt.build_mailersend_delivery_envelope(p_tenant_id, dr.id) AS sender_envelope,
      si.sender_reference,
      si.metadata,
      sp.profile AS sender_profile,
      pc.configuration,
      t.settings AS tenant_settings,
      m.recipient AS message_recipient,
      m.subject AS message_subject,
      m.body AS message_body
    FROM henvalt.delivery_requests dr
    JOIN henvalt.sending_identities si
      ON si.id = dr.sender_identity_id
     AND si.tenant_id = dr.tenant_id
     AND si.shopify_connection_id = dr.shopify_connection_id
     AND si.channel = dr.channel
     AND si.delivery_mode = dr.delivery_mode
     AND si.active IS TRUE
    JOIN henvalt.shopify_sender_profiles sp
      ON sp.id = dr.sender_profile_id
     AND sp.tenant_id = dr.tenant_id
     AND sp.shopify_connection_id = dr.shopify_connection_id
     AND sp.profile_version = dr.sender_profile_version
     AND sp.complete IS TRUE
     AND sp.postal_address_present IS TRUE
     AND sp.confirmed_at IS NOT NULL
    JOIN henvalt.provider_configs pc
      ON pc.id = si.provider_config_id
     AND pc.tenant_id = dr.tenant_id
     AND pc.channel = dr.channel
     AND pc.active IS TRUE
     AND lower(pc.provider) = lower(si.provider)
    JOIN henvalt.messages m
      ON m.id = dr.message_reference
     AND m.tenant_id = dr.tenant_id
     AND m.intervention_id = dr.intervention_id
    JOIN henvalt.opportunities o
      ON o.id = dr.opportunity_id
     AND o.tenant_id = dr.tenant_id
     AND o.shopify_connection_id = dr.shopify_connection_id
    JOIN henvalt.customers c
      ON c.id = o.customer_id
     AND c.tenant_id = o.tenant_id
    JOIN henvalt.recovery_interventions ri
      ON ri.id = dr.intervention_id
     AND ri.tenant_id = dr.tenant_id
     AND ri.shopify_connection_id = dr.shopify_connection_id
     AND ri.opportunity_id = o.id
    JOIN henvalt.recovery_sequences rs
      ON rs.id = dr.recovery_id
     AND rs.tenant_id = dr.tenant_id
     AND rs.shopify_connection_id = dr.shopify_connection_id
     AND rs.opportunity_id = o.id
    LEFT JOIN henvalt.checkouts ck
      ON ck.id = o.checkout_id
     AND ck.tenant_id = o.tenant_id
    JOIN henvalt.tenants t
      ON t.id = dr.tenant_id
     AND t.status = 'ACTIVE'
    WHERE dr.id = p_delivery_request_id
      AND dr.tenant_id = p_tenant_id
      AND dr.status = 'PENDING'
      AND dr.provider_claimed_at IS NOT NULL
      AND dr.channel = 'EMAIL'
      AND lower(COALESCE(dr.provider, '')) = 'mailersend'
      AND lower(si.provider) = 'mailersend'
      AND pc.configuration->>'credential_validated' = 'true'
      AND NULLIF(btrim(pc.configuration->>'verified_domain'), '') IS NOT NULL
      AND o.status = 'ELIGIBLE'
      AND c.email_consent IS TRUE
      AND lower(COALESCE(c.email, '')) = lower(dr.recipient_reference)
      AND COALESCE(
        (henvalt.evaluate_opportunity_communication_eligibility(dr.tenant_id, o.id)->>'allowed')::boolean,
        false
      )
      AND ri.status = 'SENDING'
      AND rs.status IN ('SCHEDULED', 'ACTIVE')
      AND (
        o.opportunity_type::text IN ('BROWSE_ABANDONMENT', 'ABANDONED_CART')
        OR (o.checkout_id IS NOT NULL AND ck.id IS NOT NULL)
      )
      AND EXISTS (
        SELECT 1
        FROM henvalt.shopify_connections sc
        WHERE sc.id = dr.shopify_connection_id
          AND sc.tenant_id = o.tenant_id
          AND sc.active IS TRUE
          AND lower(sc.shop_domain) = lower(COALESCE(
            o.metadata->>'shop_domain',
            ck.metadata->>'shop_domain',
            ''
          ))
      )
      AND (
        CASE o.opportunity_type::text
          WHEN 'BROWSE_ABANDONMENT' THEN
            NOT henvalt.browse_opportunity_advanced(
              o.tenant_id,
              o.metadata->>'session_reference',
              o.source_event_id,
              NULLIF(o.metadata->>'last_activity_at', '')::timestamptz
            )
          WHEN 'ABANDONED_CART' THEN
            o.customer_id IS NOT NULL
            AND NOT EXISTS (
              SELECT 1
              FROM henvalt.checkouts cart_checkout
              WHERE cart_checkout.tenant_id = o.tenant_id
                AND cart_checkout.customer_id = o.customer_id
                AND cart_checkout.updated_at >= COALESCE(
                  NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                  o.created_at
                )
                AND NULLIF(o.metadata->>'cart_token', '') IS NOT NULL
                AND cart_checkout.metadata->>'cart_token' = o.metadata->>'cart_token'
            )
          ELSE true
        END
      )
      AND NOT EXISTS (
        SELECT 1
        FROM henvalt.orders ord
        WHERE ord.tenant_id = o.tenant_id
          AND ord.cancelled_at IS NULL
          AND lower(COALESCE(ord.financial_status, '')) = 'paid'
          AND (
            (
              o.opportunity_type::text = 'ABANDONED_CART'
              AND ord.customer_id = o.customer_id
              AND ord.ordered_at >= COALESCE(
                NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                o.created_at
              )
            )
            OR (
              o.opportunity_type::text = 'BROWSE_ABANDONMENT'
              AND ord.customer_id = o.customer_id
              AND ord.ordered_at >= o.created_at
            )
            OR (
              o.opportunity_type::text NOT IN ('ABANDONED_CART', 'BROWSE_ABANDONMENT')
              AND ord.checkout_id = o.checkout_id
            )
          )
      )
      AND NOT EXISTS (
        SELECT 1
        FROM henvalt.email_suppressions es
        WHERE es.tenant_id = o.tenant_id
          AND es.active IS TRUE
          AND (es.customer_id = c.id OR lower(es.email_normalized) = lower(dr.recipient_reference))
      )
      AND (
        lower(split_part(si.sender_reference, '@', 2)) = lower(pc.configuration->>'verified_domain')
        OR lower(split_part(si.sender_reference, '@', 2)) LIKE '%.' || lower(pc.configuration->>'verified_domain')
      )
    ORDER BY si.updated_at DESC NULLS LAST, si.created_at DESC
    LIMIT 1
  )
  SELECT COALESCE(
    EXISTS (
      SELECT 1
      FROM selected_identity s
      WHERE lower(COALESCE(s.recipient_reference, '')) = lower(COALESCE(p_to, ''))
        AND lower(COALESCE(s.message_recipient, '')) = lower(COALESCE(p_to, ''))
        AND lower(COALESCE(s.sender_reference, '')) = lower(COALESCE(p_from_email, ''))
        AND COALESCE(s.sender_envelope->>'from_name', '') = COALESCE(p_from_name, '')
        AND (
          lower(COALESCE(s.sender_envelope->>'reply_to', '')) =
            lower(COALESCE(p_reply_to, ''))
          OR EXISTS (
            SELECT 1
            FROM henvalt.customer_conversations cc
            WHERE cc.tenant_id = p_tenant_id
              AND cc.delivery_request_id = p_delivery_request_id
              AND cc.status NOT IN ('OPTED_OUT', 'CLOSED')
              AND p_reply_to ~* '^reply\+[0-9a-f]{64}@inbound\.henvalt\.com$'
              AND cc.reply_token_hash = encode(
                extensions.digest(
                  convert_to(
                    substring(p_reply_to FROM '(?i)^reply\+([0-9a-f]{64})@inbound\.henvalt\.com$'),
                    'UTF8'
                  ),
                  'sha256'
                ),
                'hex'
              )
          )
        )
        AND s.message_subject = p_subject
        AND s.sender_envelope IS NOT NULL
        AND s.sender_envelope_sha256 = encode(
          extensions.digest(convert_to(s.sender_envelope::text, 'UTF8'), 'sha256'),
          'hex'
        )
        AND s.sender_envelope->>'from_email' = p_from_email
        AND s.sender_envelope->>'from_name' = p_from_name
        AND s.sender_envelope->>'to' = p_to
        AND s.sender_envelope->>'subject' = p_subject
        AND s.sender_envelope->>'html_body' = p_html_body
        AND s.sender_envelope->>'text_body' = p_text_body
        AND henvalt.render_shopify_sender_identity_footer(s.shopify_connection_id, s.message_body) = p_html_body
        AND henvalt.render_email_plain_text(
          henvalt.render_shopify_sender_identity_footer(s.shopify_connection_id, s.message_body)
        ) = p_text_body
    ),
    false
  );
$function$;

REVOKE ALL ON FUNCTION henvalt.assert_mailersend_delivery_envelope(uuid,uuid,text,text,text,text,text,text,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.assert_mailersend_delivery_envelope(uuid,uuid,text,text,text,text,text,text,text) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1(p_tenant_id uuid, p_delivery_request_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'vault', 'pg_temp'
AS $function$
DECLARE
  v_secret_ref text;
  v_token text;
  v_claimed_id uuid;
  v_verified_domain text;
  v_sender_domain text;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_IDENTITY_REQUIRED' USING ERRCODE = '22023';
  END IF;

  PERFORM 1 FROM henvalt.recovery_interventions ri WHERE ri.id = (SELECT dr.intervention_id FROM henvalt.delivery_requests dr WHERE dr.id = p_delivery_request_id AND dr.tenant_id = p_tenant_id) AND ri.tenant_id = p_tenant_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_FOUND'; END IF;

  UPDATE henvalt.delivery_requests dr SET provider_claimed_at = clock_timestamp(), updated_at = now() WHERE dr.id = p_delivery_request_id
     AND dr.tenant_id = p_tenant_id
     AND dr.status = 'PENDING'
     AND dr.channel = 'EMAIL'
     AND lower(COALESCE(dr.provider, '')) = 'mailersend'
     AND dr.provider_claimed_at IS NULL
     AND dr.provider_egress_started_at IS NULL
     AND EXISTS (
       SELECT 1
         FROM henvalt.opportunities o
         JOIN henvalt.customers c
           ON c.id = o.customer_id
          AND c.tenant_id = o.tenant_id
          AND c.shopify_connection_id = dr.shopify_connection_id
         JOIN henvalt.recovery_interventions ri
           ON ri.id = dr.intervention_id
          AND ri.tenant_id = dr.tenant_id
          AND ri.shopify_connection_id = dr.shopify_connection_id
          AND ri.opportunity_id = o.id
         JOIN henvalt.recovery_sequences rs
           ON rs.id = dr.recovery_id
          AND rs.tenant_id = dr.tenant_id
          AND rs.shopify_connection_id = dr.shopify_connection_id
          AND rs.opportunity_id = o.id
         JOIN henvalt.tenants t
           ON t.id = dr.tenant_id
          JOIN henvalt.shopify_connections active_sc
            ON active_sc.id = dr.shopify_connection_id
           AND active_sc.tenant_id = dr.tenant_id
           AND active_sc.active IS TRUE
        WHERE o.id = dr.opportunity_id
          AND o.tenant_id = dr.tenant_id
           AND o.shopify_connection_id = dr.shopify_connection_id
          AND o.status = 'ELIGIBLE'
          AND COALESCE((henvalt.evaluate_opportunity_communication_eligibility(dr.tenant_id, o.id)->>'allowed')::boolean, false)
          AND lower(COALESCE(c.email, '')) = lower(dr.recipient_reference)
          AND ri.status = 'SENDING'
          AND rs.status IN ('SCHEDULED', 'ACTIVE')
          AND t.status = 'ACTIVE'
          AND (
            (COALESCE((t.settings #>> '{henvalt_app,recoveryEnabled}')::boolean, false) IS TRUE AND EXISTS (
            SELECT 1
              FROM jsonb_array_elements(
                CASE
                  WHEN jsonb_typeof(t.settings #> '{henvalt_app,recovery,flows}') = 'array'
                    THEN t.settings #> '{henvalt_app,recovery,flows}'
                  ELSE '[]'::jsonb
                END
              ) AS flow
             WHERE flow->>'eventType' = CASE o.opportunity_type::text
               WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout'
               WHEN 'ABANDONED_CART' THEN 'abandoned_cart'
               WHEN 'BROWSE_ABANDONMENT' THEN
                CASE WHEN NOT henvalt.browse_opportunity_advanced(
                  o.tenant_id,
                  o.metadata->>'session_reference',
                  o.source_event_id,
                  NULLIF(o.metadata->>'last_activity_at','')::timestamptz
                ) THEN 'browse_abandonment' ELSE NULL END
               WHEN 'PAYMENT_FAILURE' THEN 'payment_failure'
               WHEN 'PAYMENT_DECLINED' THEN 'payment_failure'
               ELSE NULL
             END
               AND COALESCE((flow->>'enabled')::boolean, false) IS TRUE
          )
          )
            
          )
AND (
            CASE o.opportunity_type::text
              WHEN 'BROWSE_ABANDONMENT' THEN
                NOT henvalt.browse_opportunity_advanced(
                  o.tenant_id,
                  o.metadata->>'session_reference',
                  o.source_event_id,
                  NULLIF(o.metadata->>'last_activity_at','')::timestamptz
                ) AND
                NULLIF(o.metadata->>'shop_domain', '') IS NOT NULL
                AND EXISTS (
                  SELECT 1
                    FROM henvalt.shopify_connections sc
                   WHERE sc.id = dr.shopify_connection_id
                      AND sc.tenant_id = o.tenant_id
                     AND lower(sc.shop_domain) = lower(o.metadata->>'shop_domain')
                     AND sc.active IS TRUE
                )
                AND NOT EXISTS (
                  SELECT 1
                    FROM henvalt.orders ord
                   WHERE ord.tenant_id = o.tenant_id
                     AND ord.customer_id = o.customer_id
                     AND ord.ordered_at >= o.created_at
                     
                )
              WHEN 'ABANDONED_CART' THEN
                NULLIF(o.metadata->>'shop_domain', '') IS NOT NULL
                AND EXISTS (
                  SELECT 1
                    FROM henvalt.shopify_connections sc
                   WHERE sc.id = dr.shopify_connection_id
                      AND sc.tenant_id = o.tenant_id
                     AND lower(sc.shop_domain) = lower(o.metadata->>'shop_domain')
                     AND sc.active IS TRUE
                )
                AND NOT EXISTS (
                  SELECT 1
                    FROM henvalt.orders ord
                   WHERE ord.tenant_id = o.tenant_id
                     AND ord.customer_id = o.customer_id
                     AND ord.ordered_at >= COALESCE(
                       NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                       o.created_at
                     )
                     
                )
                AND (
                  NULLIF(o.metadata->>'cart_token', '') IS NULL
                  OR NOT EXISTS (
                    SELECT 1
                      FROM henvalt.checkouts ck
                     WHERE ck.tenant_id = o.tenant_id
                       AND ck.customer_id = o.customer_id
                       AND ck.updated_at >= COALESCE(
                         NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                         o.created_at
                       )
                       AND ck.metadata->>'cart_token' = o.metadata->>'cart_token'
                  )
                )
              ELSE
                o.checkout_id IS NOT NULL
                AND EXISTS (
                  SELECT 1
                    FROM henvalt.checkouts ck
                    JOIN henvalt.shopify_connections sc
                      ON sc.id = dr.shopify_connection_id
                      AND sc.tenant_id = ck.tenant_id
                     AND lower(sc.shop_domain) = lower(COALESCE(ck.metadata->>'shop_domain', ''))
                     AND sc.active IS TRUE
                   WHERE ck.id = o.checkout_id
                     AND ck.tenant_id = o.tenant_id
                )
                AND NOT EXISTS (
                  SELECT 1
                    FROM henvalt.orders ord
                   WHERE ord.tenant_id = o.tenant_id
                     AND ord.checkout_id = o.checkout_id
                     
                )
            END
          )
          AND NOT EXISTS (
            SELECT 1
              FROM henvalt.email_suppressions es
             WHERE es.tenant_id = o.tenant_id
               AND es.active IS TRUE
               AND (es.customer_id = c.id OR lower(es.email_normalized) = lower(dr.recipient_reference))
          )
     )
  RETURNING dr.id INTO v_claimed_id;

  IF v_claimed_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_PROVIDER_ATTEMPT_ALREADY_CLAIMED_OR_UNAUTHORIZED'
      USING ERRCODE = '42501';
  END IF;

  SELECT pc.credentials_secret_ref,
         lower(NULLIF(btrim(pc.configuration->>'verified_domain'), '')),
         lower(split_part(si.sender_reference, '@', 2))
    INTO v_secret_ref, v_verified_domain, v_sender_domain
    FROM henvalt.delivery_requests dr
    JOIN henvalt.sending_identities si
      ON si.id = dr.sender_identity_id
     AND si.tenant_id = dr.tenant_id
     AND si.shopify_connection_id = dr.shopify_connection_id
     AND si.channel = dr.channel
     AND si.delivery_mode = dr.delivery_mode
     AND si.active IS TRUE
    JOIN henvalt.shopify_sender_profiles sp
      ON sp.id = dr.sender_profile_id
     AND sp.tenant_id = dr.tenant_id
     AND sp.shopify_connection_id = dr.shopify_connection_id
     AND sp.profile_version = dr.sender_profile_version
     AND sp.complete IS TRUE
     AND sp.postal_address_present IS TRUE
     AND sp.confirmed_at IS NOT NULL
    JOIN henvalt.provider_configs pc
      ON pc.id = si.provider_config_id
     AND pc.tenant_id = dr.tenant_id
     AND pc.channel = dr.channel
     AND pc.active IS TRUE
     AND lower(pc.provider) = lower(si.provider)
   WHERE dr.id = v_claimed_id
     AND dr.tenant_id = p_tenant_id
     AND lower(si.provider) = 'mailersend'
     AND pc.configuration->>'credential_validated' = 'true'
     AND NULLIF(btrim(pc.configuration->>'verified_domain'), '') IS NOT NULL
     AND pc.credentials_secret_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     AND dr.sender_envelope_sha256 = encode(
       extensions.digest(
         convert_to(henvalt.build_mailersend_delivery_envelope(p_tenant_id, dr.id)::text, 'UTF8'),
         'sha256'
       ),
       'hex'
     )
   ORDER BY si.updated_at DESC NULLS LAST, si.created_at DESC
   LIMIT 1
   FOR SHARE OF si, sp, pc;

  IF v_secret_ref IS NULL OR v_verified_domain IS NULL OR v_sender_domain IS NULL
     OR NOT (v_sender_domain = v_verified_domain OR v_sender_domain LIKE '%.' || v_verified_domain) THEN
    RAISE EXCEPTION 'MAILERSEND_PROVIDER_CREDENTIAL_OR_SENDER_DOMAIN_UNVERIFIED'
      USING ERRCODE = '42501';
  END IF;

  SELECT ds.decrypted_secret
    INTO v_token
    FROM vault.decrypted_secrets ds
   WHERE ds.id = v_secret_ref::uuid;

  IF v_token IS NULL OR length(v_token) < 20 THEN
    RAISE EXCEPTION 'MAILERSEND_PROVIDER_CREDENTIAL_UNAVAILABLE' USING ERRCODE = '42501';
  END IF;

  RETURN v_token;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.mark_mailersend_provider_egress_started(p_tenant_id uuid, p_delivery_request_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'auth', 'pg_temp'
AS $function$
DECLARE
  v_intervention_id uuid;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_request henvalt.delivery_requests%ROWTYPE;
  v_provider_config_id uuid;
  v_sender_envelope jsonb;
  v_sender_envelope_sha256 text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_EGRESS_IDENTITY_REQUIRED' USING ERRCODE='22023';
  END IF;

  -- Resolve the parent without locking the child. Every lifecycle writer then
  -- takes the canonical parent -> request lock order.
  SELECT dr.intervention_id INTO v_intervention_id
    FROM henvalt.delivery_requests dr
   WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  SELECT * INTO v_intervention
    FROM henvalt.recovery_interventions ri
   WHERE ri.id=v_intervention_id AND ri.tenant_id=p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_FOUND'; END IF;

  SELECT * INTO v_request
    FROM henvalt.delivery_requests dr
   WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  IF v_intervention.status <> 'SENDING'
     OR v_intervention.delivery_frozen_at IS NOT NULL THEN
    RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_SENDABLE';
  END IF;
  IF v_request.status <> 'PENDING'
     OR v_request.provider_claimed_at IS NULL
     OR v_request.channel <> 'EMAIL'
     OR lower(COALESCE(v_request.provider,'')) <> 'mailersend' THEN
    RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_EGRESS_READY';
  END IF;
  IF EXISTS (
    SELECT 1 FROM henvalt.delivery_requests newer
     WHERE newer.tenant_id=p_tenant_id
       AND newer.intervention_id=v_intervention_id
       AND newer.generation_number > v_request.generation_number
  ) THEN
    RAISE EXCEPTION 'STALE_DELIVERY_GENERATION';
  END IF;
  IF v_request.provider_egress_started_at IS NOT NULL THEN
    RAISE EXCEPTION 'DELIVERY_PROVIDER_EGRESS_ALREADY_STARTED';
  END IF;

  IF v_request.sender_identity_id IS NULL
     OR v_request.sender_profile_id IS NULL
     OR v_request.sender_profile_version IS NULL
     OR v_request.sender_envelope_sha256 IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_ENVELOPE_MISSING' USING ERRCODE='55000';
  END IF;

  PERFORM 1 FROM henvalt.shopify_connections sc
   WHERE sc.id=v_request.shopify_connection_id
     AND sc.tenant_id=p_tenant_id AND sc.active IS TRUE
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_SHOPIFY_CONNECTION_INACTIVE' USING ERRCODE='55000'; END IF;

  SELECT si.provider_config_id INTO v_provider_config_id
    FROM henvalt.sending_identities si
   WHERE si.id=v_request.sender_identity_id
     AND si.tenant_id=p_tenant_id
     AND si.shopify_connection_id=v_request.shopify_connection_id;
  IF NOT FOUND OR v_provider_config_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_IDENTITY_STALE' USING ERRCODE='55000';
  END IF;

  PERFORM 1 FROM henvalt.provider_configs pc
   WHERE pc.id=v_provider_config_id AND pc.tenant_id=p_tenant_id AND pc.active IS TRUE
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_PROVIDER_CONFIG_STALE' USING ERRCODE='55000'; END IF;

  PERFORM 1 FROM henvalt.sending_identities si
   WHERE si.id=v_request.sender_identity_id
     AND si.tenant_id=p_tenant_id
     AND si.shopify_connection_id=v_request.shopify_connection_id
     AND si.provider_config_id=v_provider_config_id
     AND si.active IS TRUE
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_SENDER_IDENTITY_STALE' USING ERRCODE='55000'; END IF;

  PERFORM 1 FROM henvalt.shopify_sender_profiles sp
   WHERE sp.id=v_request.sender_profile_id
     AND sp.tenant_id=p_tenant_id
     AND sp.shopify_connection_id=v_request.shopify_connection_id
     AND sp.profile_version=v_request.sender_profile_version
     AND sp.complete IS TRUE
     AND sp.postal_address_present IS TRUE
     AND sp.confirmed_at IS NOT NULL
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_SENDER_PROFILE_STALE' USING ERRCODE='55000'; END IF;

  v_sender_envelope := henvalt.build_mailersend_delivery_envelope(p_tenant_id,p_delivery_request_id);
  IF v_sender_envelope IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_ENVELOPE_STALE' USING ERRCODE='55000';
  END IF;
  v_sender_envelope_sha256 := encode(
    extensions.digest(convert_to(v_sender_envelope::text,'UTF8'),'sha256'),'hex'
  );
  IF v_request.sender_envelope_sha256 IS DISTINCT FROM v_sender_envelope_sha256 THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_ENVELOPE_STALE' USING ERRCODE='55000';
  END IF;

  -- Recheck the global default-deny interlock after all row locks and as close
  -- as possible to the HTTP request. This shares the control-row lock with the
  -- operator setter, so closing the gate serializes with this boundary.
  PERFORM henvalt.assert_provider_sending_enabled();

  UPDATE henvalt.delivery_requests
     SET status='UNKNOWN',
         provider_egress_started_at=clock_timestamp(),
         updated_at=clock_timestamp()
   WHERE id=p_delivery_request_id
     AND tenant_id=p_tenant_id
     AND status='PENDING'
     AND provider_claimed_at IS NOT NULL
     AND provider_egress_started_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_EGRESS_COMPARE_AND_SET_LOST'; END IF;

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.get_mailersend_reply_to_for_delivery(p_tenant_id uuid, p_delivery_request_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'vault', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_customer uuid;
  v_opportunity uuid;
  v_recovery uuid;
  v_intervention uuid;
  v_enabled boolean := false;
  v_secret text;
  v_inbound_secret text;
  v_token text;
  v_status text;
BEGIN
  SELECT c.id, op.id, rs.id, ri.id, COALESCE((t.settings->>'reply_handling_enabled')::boolean, false)
    INTO v_customer, v_opportunity, v_recovery, v_intervention, v_enabled
  FROM henvalt.delivery_requests dr
  JOIN henvalt.recovery_interventions ri
    ON ri.id = dr.intervention_id AND ri.tenant_id = dr.tenant_id AND ri.shopify_connection_id = dr.shopify_connection_id
  JOIN henvalt.recovery_sequences rs
    ON rs.id = dr.recovery_id AND rs.tenant_id = dr.tenant_id AND rs.shopify_connection_id = dr.shopify_connection_id
  JOIN henvalt.opportunities op
    ON op.id = dr.opportunity_id AND op.tenant_id = dr.tenant_id AND op.shopify_connection_id = dr.shopify_connection_id
  JOIN henvalt.shopify_connections sc
    ON sc.id = dr.shopify_connection_id AND sc.tenant_id = dr.tenant_id AND sc.active IS TRUE
  JOIN henvalt.customers c
    ON c.id = op.customer_id AND c.tenant_id = dr.tenant_id
  JOIN henvalt.tenants t ON t.id = dr.tenant_id
  WHERE dr.id = p_delivery_request_id
    AND dr.tenant_id = p_tenant_id
    AND dr.status = 'PENDING' AND dr.provider_claimed_at IS NOT NULL AND dr.sender_envelope_sha256 IS NOT NULL AND dr.provider_egress_started_at IS NULL
    AND dr.channel = 'EMAIL'
    AND t.status = 'ACTIVE'
    AND COALESCE((henvalt.evaluate_opportunity_communication_eligibility(dr.tenant_id, op.id)->>'allowed')::boolean, false);

  IF NOT FOUND OR NOT v_enabled THEN
    RETURN NULL;
  END IF;

  SELECT decrypted_secret INTO v_secret
  FROM vault.decrypted_secrets
  WHERE name = 'henvalt_reply_routing_token_secret'
  LIMIT 1;

  IF v_secret IS NULL OR length(v_secret) < 32 THEN
    RAISE EXCEPTION 'HENVALT reply routing token secret is not configured';
  END IF;

  SELECT decrypted_secret INTO v_inbound_secret
  FROM vault.decrypted_secrets
  WHERE name = 'henvalt_mailersend_inbound_route_secret'
  LIMIT 1;

  IF v_inbound_secret IS NULL OR length(v_inbound_secret) < 32 THEN
    RETURN NULL;
  END IF;

  v_token := encode(
    extensions.hmac(
      convert_to(p_tenant_id::text || ':' || p_delivery_request_id::text, 'UTF8'),
      convert_to(v_secret, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  INSERT INTO henvalt.customer_conversations (
    tenant_id, delivery_request_id, customer_id, opportunity_id,
    recovery_id, intervention_id, reply_token_hash
  ) VALUES (
    p_tenant_id, p_delivery_request_id, v_customer, v_opportunity,
    v_recovery, v_intervention,
    encode(extensions.digest(convert_to(v_token,'UTF8'),'sha256'),'hex')
  )
  ON CONFLICT (tenant_id, delivery_request_id)
  DO UPDATE SET
    customer_id = EXCLUDED.customer_id,
    opportunity_id = EXCLUDED.opportunity_id,
    recovery_id = EXCLUDED.recovery_id,
    intervention_id = EXCLUDED.intervention_id,
    reply_token_hash = EXCLUDED.reply_token_hash,
    updated_at = now()
  WHERE henvalt.customer_conversations.status NOT IN ('OPTED_OUT','CLOSED');

  SELECT status INTO v_status
  FROM henvalt.customer_conversations
  WHERE tenant_id = p_tenant_id AND delivery_request_id = p_delivery_request_id;

  IF v_status IN ('OPTED_OUT','CLOSED') THEN
    RETURN NULL;
  END IF;

  RETURN 'reply+' || v_token || '@inbound.henvalt.com';
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.get_mailersend_reply_to_for_delivery(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.get_mailersend_reply_to_for_delivery(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.configure_mailersend_provider(p_tenant_id uuid, p_api_token text, p_sender_email text, p_from_name text, p_reply_to text, p_domain_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'henvalt', 'vault'
AS $function$
declare
 v_secret_id uuid;
 v_provider_id uuid;
 v_sender_id uuid;
 v_existing_ref text;
begin
 if p_tenant_id is null or p_api_token is null or length(p_api_token)<20 or length(p_api_token)>512
   or p_sender_email is null or p_from_name is null or p_domain_name is null then
   raise exception 'INVALID_CONFIGURATION' using errcode='22023';
 end if;
 perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||':mailersend',0));
 if not exists(select 1 from henvalt.tenants where id=p_tenant_id and status='ACTIVE') then
   raise exception 'TENANT_NOT_ACTIVE' using errcode='22023';
 end if;
 select id,credentials_secret_ref into v_provider_id,v_existing_ref
 from henvalt.provider_configs
 where tenant_id=p_tenant_id and channel='EMAIL' and provider='mailersend'
 order by updated_at desc nulls last,created_at desc limit 1 for update;
 if v_existing_ref is not null
   and v_existing_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
   and exists(select 1 from vault.secrets where id=v_existing_ref::uuid) then
   v_secret_id:=v_existing_ref::uuid;
   perform vault.update_secret(v_secret_id,p_api_token,'henvalt-mailersend-'||p_tenant_id::text,'HENVALT managed MailerSend API credential');
 else
   v_secret_id:=vault.create_secret(p_api_token,'henvalt-mailersend-'||p_tenant_id::text,'HENVALT managed MailerSend API credential');
 end if;
 if v_provider_id is null then
  insert into henvalt.provider_configs(tenant_id,channel,provider,credentials_secret_ref,configuration,active)
  values(p_tenant_id,'EMAIL','mailersend',v_secret_id::text,
   jsonb_build_object('credential_storage','supabase_vault','credential_validated',true,'verified_domain',p_domain_name,'configured_at',now()),true)
  returning id into v_provider_id;
 else
  update henvalt.provider_configs set credentials_secret_ref=v_secret_id::text,
   configuration=coalesce(configuration,'{}'::jsonb)||jsonb_build_object('credential_storage','supabase_vault','credential_validated',true,'verified_domain',p_domain_name,'configured_at',now()),
   active=true,updated_at=now() where id=v_provider_id;
 end if;
 select id into v_sender_id from henvalt.sending_identities
 where tenant_id=p_tenant_id and channel='EMAIL' and provider='mailersend' and delivery_mode='HENVALT_MANAGED'
   and shopify_connection_id IS NULL
 order by updated_at desc nulls last,created_at desc limit 1 for update;
 if v_sender_id is null then
  insert into henvalt.sending_identities(tenant_id,channel,delivery_mode,provider,sender_reference,provider_config_id,active,metadata)
  values(p_tenant_id,'EMAIL','HENVALT_MANAGED','mailersend',p_sender_email,v_provider_id,true,
   jsonb_build_object('from_name',p_from_name,'reply_to',coalesce(p_reply_to,p_sender_email),'verified_domain',p_domain_name,'credential_validated',true))
  returning id into v_sender_id;
 else
  update henvalt.sending_identities set sender_reference=p_sender_email,provider_config_id=v_provider_id,active=true,
   metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('from_name',p_from_name,'reply_to',coalesce(p_reply_to,p_sender_email),'verified_domain',p_domain_name,'credential_validated',true),
   updated_at=now() where id=v_sender_id;
 end if;
 return jsonb_build_object('configured',true,'provider_configured',true,'sender_configured',true);
end;
$function$;

REVOKE ALL ON FUNCTION henvalt.configure_mailersend_provider(uuid,text,text,text,text,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.configure_mailersend_provider(uuid,text,text,text,text,text) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.configure_mailersend_connection_provider(
  p_tenant_id uuid, p_shop_domain text, p_api_token text, p_sender_email text,
  p_from_name text, p_reply_to text, p_domain_name text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, auth, pg_temp
AS $function$
DECLARE
  v_connection henvalt.shopify_connections%ROWTYPE;
  v_provider_config_id uuid;
  v_sender_identity_id uuid;
  v_profile_ready boolean := false;
  v_domain text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_tenant_id IS NULL OR NULLIF(btrim(p_shop_domain),'') IS NULL
     OR NULLIF(btrim(p_sender_email),'') IS NULL
     OR NULLIF(btrim(p_domain_name),'') IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_CONNECTION_CONFIGURATION_REQUIRED' USING ERRCODE='22023';
  END IF;
  v_domain := lower(btrim(p_domain_name));
  IF p_sender_email !~* '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
     OR NOT (lower(split_part(p_sender_email,'@',2))=v_domain
       OR lower(split_part(p_sender_email,'@',2)) LIKE '%.'||v_domain) THEN
    RAISE EXCEPTION 'MAILERSEND_SENDER_DOMAIN_MISMATCH' USING ERRCODE='22023';
  END IF;

  SELECT * INTO v_connection FROM henvalt.shopify_connections sc
   WHERE sc.tenant_id=p_tenant_id
     AND lower(sc.shop_domain)=lower(btrim(p_shop_domain))
     AND sc.active IS TRUE
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACTIVE_SHOPIFY_CONNECTION_NOT_FOUND' USING ERRCODE='42501'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    p_tenant_id::text||':mailersend:'||v_connection.id::text,0
  ));

  IF EXISTS (
    SELECT 1 FROM henvalt.sending_identities si
     WHERE si.tenant_id=p_tenant_id AND si.shopify_connection_id IS NOT NULL
       AND si.active IS TRUE AND lower(si.provider)='mailersend'
       AND lower(split_part(si.sender_reference,'@',2))<>v_domain
  ) THEN
    RAISE EXCEPTION 'MAILERSEND_SHARED_PROVIDER_DOMAIN_MISMATCH' USING ERRCODE='22023';
  END IF;

  PERFORM henvalt.configure_mailersend_provider(
    p_tenant_id,p_api_token,p_sender_email,p_from_name,p_reply_to,v_domain
  );

  SELECT pc.id INTO v_provider_config_id FROM henvalt.provider_configs pc
   WHERE pc.tenant_id=p_tenant_id AND pc.channel='EMAIL'
     AND lower(pc.provider)='mailersend' AND pc.active IS TRUE
     AND pc.configuration->>'credential_validated'='true'
     AND lower(pc.configuration->>'verified_domain')=v_domain
     AND pc.credentials_secret_ref IS NOT NULL
   ORDER BY pc.updated_at DESC NULLS LAST,pc.created_at DESC
   LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'MAILERSEND_PROVIDER_CONFIGURATION_NOT_READY' USING ERRCODE='42501'; END IF;

  SELECT si.id INTO v_sender_identity_id FROM henvalt.sending_identities si
   WHERE si.tenant_id=p_tenant_id AND si.shopify_connection_id=v_connection.id
     AND si.channel='EMAIL' AND si.delivery_mode='HENVALT_MANAGED'
     AND lower(si.provider)='mailersend' AND si.active IS TRUE
   FOR UPDATE;
  IF FOUND THEN
    UPDATE henvalt.sending_identities
       SET sender_reference=p_sender_email,provider_config_id=v_provider_config_id,
           active=true,
           metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object(
             'from_name',p_from_name,'reply_to',coalesce(p_reply_to,p_sender_email),
             'verified_domain',v_domain,'credential_validated',true),
           updated_at=now()
     WHERE id=v_sender_identity_id AND tenant_id=p_tenant_id
       AND shopify_connection_id=v_connection.id;
  ELSE
    INSERT INTO henvalt.sending_identities(
      tenant_id,shopify_connection_id,channel,delivery_mode,provider,
      sender_reference,provider_config_id,active,metadata
    ) VALUES (
      p_tenant_id,v_connection.id,'EMAIL','HENVALT_MANAGED','mailersend',
      p_sender_email,v_provider_config_id,true,
      jsonb_build_object('from_name',p_from_name,
        'reply_to',coalesce(p_reply_to,p_sender_email),
        'verified_domain',v_domain,'credential_validated',true)
    ) RETURNING id INTO v_sender_identity_id;
  END IF;

  UPDATE henvalt.sending_identities SET active=false,updated_at=now()
   WHERE tenant_id=p_tenant_id AND shopify_connection_id IS NULL
     AND channel='EMAIL' AND lower(provider)='mailersend' AND active IS TRUE;

  SELECT EXISTS (
    SELECT 1 FROM henvalt.shopify_sender_profiles sp
     WHERE sp.tenant_id=p_tenant_id AND sp.shopify_connection_id=v_connection.id
       AND sp.complete IS TRUE AND sp.postal_address_present IS TRUE
       AND sp.confirmed_at IS NOT NULL
  ) INTO v_profile_ready;

  RETURN jsonb_build_object(
    'configured',true,'connection_sender_configured',true,
    'shopify_connection_id',v_connection.id,'shop_domain',v_connection.shop_domain,
    'sender_identity_id',v_sender_identity_id,'provider_config_id',v_provider_config_id,
    'provider_config_shared',true,'profile_ready',v_profile_ready,
    'ready_for_delivery',v_profile_ready
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.configure_mailersend_connection_provider(uuid,text,text,text,text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.configure_mailersend_connection_provider(uuid,text,text,text,text,text,text)
  TO service_role;


CREATE OR REPLACE FUNCTION henvalt.record_delivery_result(p_delivery_request_id uuid, p_provider text, p_provider_message_id text, p_provider_status_code integer, p_state henvalt.delivery_state, p_error_class text, p_retryable boolean, p_provider_response jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt', 'public' AS $function$ DECLARE v_tenant_id uuid; v_intervention_id uuid; v_current_state henvalt.delivery_state; v_provider_egress_started_at timestamptz; v_intervention_status henvalt.intervention_status; v_attempt_number integer; v_attempt_id uuid; v_latest_attempt_id uuid; BEGIN IF p_state IS NULL THEN RAISE EXCEPTION 'Delivery state is required'; END IF; SELECT tenant_id, intervention_id INTO v_tenant_id, v_intervention_id FROM henvalt.delivery_requests WHERE id = p_delivery_request_id; IF NOT FOUND THEN RAISE EXCEPTION 'Delivery request not found: %', p_delivery_request_id; END IF; PERFORM 1 FROM henvalt.recovery_interventions WHERE id = v_intervention_id AND tenant_id = v_tenant_id FOR UPDATE; IF NOT FOUND THEN RAISE EXCEPTION 'Delivery intervention not found: %', v_intervention_id; END IF; SELECT tenant_id, intervention_id, status, provider_egress_started_at INTO v_tenant_id, v_intervention_id, v_current_state, v_provider_egress_started_at FROM henvalt.delivery_requests WHERE id = p_delivery_request_id FOR UPDATE; IF NOT FOUND THEN RAISE EXCEPTION 'Delivery request not found: %', p_delivery_request_id; END IF; /* * Identical terminal-state callbacks are idempotent replays. */ IF v_current_state IN ('DELIVERED', 'FAILED', 'REJECTED') AND p_state = v_current_state THEN SELECT id INTO v_latest_attempt_id FROM henvalt.delivery_attempts WHERE delivery_request_id = p_delivery_request_id ORDER BY attempt_number DESC LIMIT 1; RETURN v_latest_attempt_id; END IF; /* * Terminal states cannot be downgraded or changed. */ IF v_current_state = 'DELIVERED' THEN RAISE EXCEPTION 'Invalid delivery transition: DELIVERED -> %', p_state; END IF; IF v_current_state = 'FAILED' THEN RAISE EXCEPTION 'Invalid delivery transition: FAILED -> %', p_state; END IF; IF v_current_state = 'REJECTED' THEN RAISE EXCEPTION 'Invalid delivery transition: REJECTED -> %', p_state; END IF; /* * PENDING can receive an initial provider result. */ IF v_current_state = 'PENDING' THEN IF v_provider_egress_started_at IS NOT NULL OR p_state NOT IN ('FAILED','REJECTED') OR COALESCE(p_provider_response->>'henvalt_delivery_stage','') <> 'pre_provider' THEN RAISE EXCEPTION 'Provider outcome cannot be recorded before egress: PENDING -> %', p_state USING ERRCODE='55000'; END IF; END IF; IF v_current_state = 'UNKNOWN' AND v_provider_egress_started_at IS NULL THEN RAISE EXCEPTION 'UNKNOWN delivery state requires a durable egress marker' USING ERRCODE='55000'; END IF; /* * ACCEPTED represents provider handoff. */ IF v_current_state = 'ACCEPTED' AND p_state NOT IN ( 'DELIVERED', 'FAILED', 'UNKNOWN' ) THEN RAISE EXCEPTION 'Invalid delivery transition: ACCEPTED -> %', p_state; END IF; /* * UNKNOWN may later resolve. */ IF v_current_state = 'UNKNOWN' AND p_state NOT IN ( 'ACCEPTED', 'DELIVERED', 'FAILED', 'REJECTED', 'UNKNOWN' ) THEN RAISE EXCEPTION 'Invalid delivery transition: UNKNOWN -> %', p_state; END IF; /* * Lock the intervention lifecycle. */ SELECT status INTO v_intervention_status FROM henvalt.recovery_interventions WHERE id = v_intervention_id FOR UPDATE; IF NOT FOUND THEN RAISE EXCEPTION 'Intervention not found: %', v_intervention_id; END IF; SELECT COALESCE(MAX(attempt_number), 0) + 1 INTO v_attempt_number FROM henvalt.delivery_attempts WHERE delivery_request_id = p_delivery_request_id; INSERT INTO henvalt.delivery_attempts ( id, tenant_id, delivery_request_id, attempt_number, provider, provider_message_id, provider_status_code, state, error_class, retryable, provider_response, attempted_at ) VALUES ( gen_random_uuid(), v_tenant_id, p_delivery_request_id, v_attempt_number, p_provider, p_provider_message_id, p_provider_status_code, p_state, p_error_class, p_retryable, COALESCE(p_provider_response, '{}'::jsonb), now() ) RETURNING id INTO v_attempt_id; UPDATE henvalt.delivery_requests SET status = p_state, provider = COALESCE(p_provider, provider), provider_message_id = COALESCE(p_provider_message_id, provider_message_id), updated_at = now() WHERE id = p_delivery_request_id; /* * Provider accepted the message. * This means SENT, not DELIVERED. */ IF p_state = 'ACCEPTED' AND v_intervention_status = 'SENDING' THEN UPDATE henvalt.recovery_interventions SET status = 'SENT', updated_at = now() WHERE id = v_intervention_id; END IF; /* * Provider confirms actual delivery. */ IF p_state = 'DELIVERED' AND v_intervention_status IN ('SENDING', 'SENT') THEN UPDATE henvalt.recovery_interventions SET status = 'DELIVERED', updated_at = now() WHERE id = v_intervention_id; END IF; RETURN v_attempt_id; END; $function$;
REVOKE ALL ON FUNCTION henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) TO service_role;

COMMIT;