-- Targeted synthetic schema slice, not full production migration replay.
-- Evaluators below are exact staging catalog definitions (read-only snapshot).
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA henvalt;
GRANT USAGE ON SCHEMA henvalt TO service_role,anon,authenticated;
CREATE TYPE henvalt.opportunity_status AS ENUM ('DETECTED','ELIGIBLE','INELIGIBLE','SUPPRESSED','EXPIRED','RECOVERED','CLOSED');
CREATE TABLE henvalt.tenants(id uuid PRIMARY KEY,status text NOT NULL,settings jsonb DEFAULT '{}');
CREATE TABLE henvalt.shopify_connections(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,active boolean NOT NULL,reauth_required_at timestamptz);
CREATE TABLE henvalt.customers(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections,email text,email_consent boolean,metadata jsonb DEFAULT '{}');
CREATE TABLE henvalt.checkouts(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections,metadata jsonb DEFAULT '{}');
CREATE TABLE henvalt.canonical_events(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections);
CREATE TABLE henvalt.opportunities(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections,customer_id uuid REFERENCES henvalt.customers,checkout_id uuid REFERENCES henvalt.checkouts,source_event_id uuid REFERENCES henvalt.canonical_events,opportunity_type text NOT NULL,status henvalt.opportunity_status NOT NULL,value_at_risk numeric,expires_at timestamptz);
CREATE TABLE henvalt.orders(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections,checkout_id uuid REFERENCES henvalt.checkouts,cancelled_at timestamptz,financial_status text);
CREATE TABLE henvalt.recovery_sequences(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),tenant_id uuid NOT NULL REFERENCES henvalt.tenants,shopify_connection_id uuid REFERENCES henvalt.shopify_connections,opportunity_id uuid NOT NULL REFERENCES henvalt.opportunities,status text NOT NULL,started_at timestamptz,UNIQUE(tenant_id,opportunity_id));
CREATE TABLE henvalt.email_suppressions(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),tenant_id uuid NOT NULL,customer_id uuid,email_normalized text,active boolean);
CREATE TABLE henvalt.country_code_registry(country_code text PRIMARY KEY,enabled boolean);
CREATE TABLE henvalt.communication_jurisdiction_policies(country_code text PRIMARY KEY,policy_profile text,policy_version text,enabled boolean);
CREATE TABLE henvalt.provider_send_control(control_key text PRIMARY KEY,provider_sending_enabled boolean);
CREATE OR REPLACE FUNCTION henvalt.evaluate_communication_eligibility(p_tenant_id uuid, p_customer_id uuid, p_country_code text, p_message_purpose text, p_evidence jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_customer henvalt.customers%ROWTYPE;
  v_policy henvalt.communication_jurisdiction_policies%ROWTYPE;
  v_country text := upper(nullif(btrim(p_country_code), ''));
  v_consent_state text;
  v_compliance jsonb;
  v_allowed boolean := false;
  v_basis text := 'none';
  v_reason text := 'insufficient_evidence';
  v_purpose text := lower(coalesce(p_message_purpose, ''));
  v_global_fallback boolean := false;
  v_consent_source text;
  v_consent_updated_at text;
  v_consent_timestamp timestamptz;
  v_explicit_consent boolean := false;
BEGIN
  IF p_tenant_id IS NULL OR p_customer_id IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','identity_required');
  END IF;

  SELECT * INTO v_customer
  FROM henvalt.customers
  WHERE id=p_customer_id AND tenant_id=p_tenant_id;

  IF NOT FOUND OR nullif(btrim(v_customer.email),'') IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','customer_or_email_missing');
  END IF;

  IF EXISTS (
    SELECT 1 FROM henvalt.email_suppressions s
    WHERE s.tenant_id=p_tenant_id AND s.active IS TRUE
      AND (s.customer_id=p_customer_id OR lower(s.email_normalized)=lower(v_customer.email))
  ) THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','active_suppression');
  END IF;

  IF lower(coalesce(v_customer.metadata->>'email_marketing_consent_state',''))='unsubscribed'
     OR lower(coalesce(v_customer.metadata->>'shopify_email_marketing_consent_state',''))='unsubscribed'
     OR lower(coalesce(v_customer.metadata->>'consent_state',''))='unsubscribed' THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','explicit_unsubscribe_or_nonconsent');
  END IF;

  IF v_country IS NULL OR NOT EXISTS (
    SELECT 1 FROM henvalt.country_code_registry r
    WHERE r.country_code=v_country AND r.enabled IS TRUE
  ) THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','recipient_jurisdiction_unknown','country_code',v_country);
  END IF;

  v_consent_state := lower(coalesce(
    v_customer.metadata->>'email_marketing_consent_state',
    v_customer.metadata->>'shopify_email_marketing_consent_state',
    v_customer.metadata->>'consent_state',
    ''
  ));
  v_consent_source := COALESCE(nullif(btrim(v_customer.metadata->>'email_consent_source'),''),CASE WHEN v_customer.metadata->>'source'='shopify_email_marketing_consent_webhook' THEN 'shopify_customer_marketing_consent' ELSE NULL END);
  v_consent_updated_at := COALESCE(nullif(btrim(v_customer.metadata->>'consent_updated_at'),''), nullif(btrim(v_customer.metadata->>'email_marketing_consent_updated_at'),''));

  IF v_consent_updated_at IS NOT NULL THEN
    BEGIN
      v_consent_timestamp := v_consent_updated_at::timestamptz;
    EXCEPTION WHEN others THEN
      v_consent_timestamp := NULL;
    END;
  END IF;

  v_explicit_consent :=
    v_customer.email_consent IS TRUE
    AND v_consent_state='subscribed'
    AND v_consent_source='shopify_customer_marketing_consent'
    AND v_consent_timestamp IS NOT NULL
    AND v_consent_timestamp <= now() + interval '5 minutes';

  SELECT * INTO v_policy
  FROM henvalt.communication_jurisdiction_policies
  WHERE country_code=v_country AND enabled IS TRUE;

  IF NOT FOUND THEN
    v_global_fallback := true;
    v_policy.policy_profile := 'GLOBAL_EXPLICIT_CONSENT';
    v_policy.policy_version := '2026-11-global-baseline-v2';
  END IF;

  SELECT COALESCE(settings->'messaging_compliance','{}'::jsonb)
  INTO v_compliance
  FROM henvalt.tenants
  WHERE id=p_tenant_id;

  -- Sender identity is assembled from the Shopify shop identity and HENVALT's
  -- managed sending identity. Do not require a separate merchant profile globally.
  -- Jurisdiction-specific mandatory fields remain enforced below.

  IF v_country='US' AND NOT COALESCE((v_compliance->>'postal_address_present')::boolean,false) THEN
    RETURN jsonb_build_object(
      'allowed',false,'decision','DENY','reason','us_postal_address_missing',
      'country_code',v_country,'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version
    );
  END IF;

  IF v_explicit_consent AND v_global_fallback THEN
    RETURN jsonb_build_object(
      'allowed',true,'decision','ALLOW',
      'basis','verified_shopify_subscribed_consent',
      'reason','authoritative_shopify_consent_state_and_timestamp_present',
      'country_code',v_country,
      'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version,
      'consent_source',v_consent_source,
      'consent_updated_at',v_consent_timestamp,
      'evaluated_at',now()
    );
  END IF;

  IF v_global_fallback THEN
    RETURN jsonb_build_object(
      'allowed',false,'decision','DENY',
      'reason','global_explicit_consent_evidence_incomplete',
      'country_code',v_country,
      'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version,
      'required_evidence',jsonb_build_array(
        'email_consent_true',
        'authoritative_shopify_subscribed_state',
        'recognized_shopify_consent_source',
        'valid_non_future_consent_timestamp'
      )
    );
  END IF;

  IF v_policy.policy_profile='US_CAN_SPAM' THEN
    IF coalesce((v_compliance->>'can_spam_compliance_confirmed')::boolean,false)
      AND coalesce((p_evidence->>'merchant_identity_present')::boolean,false)
      AND coalesce((p_evidence->>'postal_address_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false)
      AND v_purpose IN ('abandoned_checkout_recovery','abandoned_cart_recovery') THEN
      v_allowed:=true; v_basis:='us_can_spam_commercial_email_compliance';
      v_reason:='merchant_attested_can_spam_controls_and_recovery_purpose';
    ELSE
      v_reason:='us_merchant_compliance_or_message_requirements_missing';
    END IF;
  ELSIF v_policy.policy_profile='UK_PECR' THEN
    IF coalesce((p_evidence->>'contact_collected_directly')::boolean,false)
      AND coalesce((p_evidence->>'obtained_while_negotiating_sale')::boolean,false)
      AND coalesce((p_evidence->>'similar_products_only')::boolean,false)
      AND coalesce((p_evidence->>'opt_out_offered_at_collection')::boolean,false)
      AND coalesce((p_evidence->>'opt_out_in_message')::boolean,false)
      AND coalesce((p_evidence->>'soft_opt_in_not_declined')::boolean,false) THEN
      v_allowed:=true; v_basis:='uk_pecr_products_services_soft_opt_in';
      v_reason:='all_soft_opt_in_evidence_present';
    ELSE
      v_reason:='uk_soft_opt_in_evidence_incomplete';
    END IF;
  ELSIF v_policy.policy_profile='CA_CASL' THEN
    IF coalesce((p_evidence->>'casl_implied_consent_verified')::boolean,false)
      AND coalesce((p_evidence->>'casl_consent_expiry_valid')::boolean,false)
      AND coalesce((p_evidence->>'casl_identification_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false) THEN
      v_allowed:=true; v_basis:='canada_casl_documented_implied_consent';
      v_reason:='merchant_supplied_casl_evidence_present';
    ELSE
      v_reason:='abandoned_cart_alone_is_not_casl_consent';
    END IF;
  ELSIF v_policy.policy_profile='AU_SPAM_ACT' THEN
    IF coalesce((p_evidence->>'au_inferred_consent_verified')::boolean,false)
      AND coalesce((p_evidence->>'au_relevance_to_relationship_verified')::boolean,false)
      AND coalesce((p_evidence->>'sender_identification_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false) THEN
      v_allowed:=true; v_basis:='australia_documented_inferred_consent';
      v_reason:='merchant_supplied_inferred_consent_evidence_present';
    ELSE
      v_reason:='australian_consent_evidence_incomplete';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'allowed',v_allowed,
    'decision',CASE WHEN v_allowed THEN 'ALLOW' ELSE 'DENY' END,
    'reason',v_reason,
    'basis',CASE WHEN v_allowed THEN v_basis ELSE NULL END,
    'country_code',v_country,
    'policy_profile',v_policy.policy_profile,
    'policy_version',v_policy.policy_version,
    'message_purpose',v_purpose,
    'evaluated_at',now()
  );
END;
$function$;
CREATE OR REPLACE FUNCTION henvalt.evaluate_opportunity_communication_eligibility(p_tenant_id uuid, p_opportunity_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_customer_id uuid;
  v_country text;
  v_country_source text;
  v_purpose text;
  v_evidence jsonb;
  v_result jsonb;
BEGIN
  SELECT
    op.customer_id,
    COALESCE(NULLIF(upper(btrim(ck.metadata->>'country_code')), ''),
             NULLIF(upper(btrim(c.metadata->>'country_code')), '')),
    COALESCE(ck.metadata->>'country_code_source', c.metadata->>'country_code_source'),
    CASE op.opportunity_type::text
      WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout_recovery'
      WHEN 'ABANDONED_CART' THEN 'abandoned_cart_recovery'
      WHEN 'BROWSE_ABANDONMENT' THEN 'browse_abandonment_recovery'
      ELSE lower(op.opportunity_type::text) || '_recovery'
    END,
    COALESCE(t.settings->'messaging_compliance','{}'::jsonb)
  INTO v_customer_id, v_country, v_country_source, v_purpose, v_evidence
  FROM henvalt.opportunities op
  JOIN henvalt.tenants t ON t.id=op.tenant_id
  LEFT JOIN henvalt.customers c ON c.id=op.customer_id AND c.tenant_id=op.tenant_id
  LEFT JOIN henvalt.checkouts ck ON ck.id=op.checkout_id AND ck.tenant_id=op.tenant_id
  WHERE op.id=p_opportunity_id AND op.tenant_id=p_tenant_id;

  IF NOT FOUND OR v_customer_id IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','opportunity_or_customer_missing');
  END IF;

  v_result := henvalt.evaluate_communication_eligibility(
    p_tenant_id, v_customer_id, v_country, v_purpose, v_evidence
  );

  RETURN v_result || jsonb_build_object(
    'country_code_source', v_country_source,
    'opportunity_id', p_opportunity_id
  );
END;
$function$;
CREATE OR REPLACE FUNCTION henvalt.provider_sending_is_enabled()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
  SELECT COALESCE(
    (SELECT c.provider_sending_enabled
       FROM henvalt.provider_send_control c
      WHERE c.control_key = 'global'),
    false
  );
$function$;
CREATE OR REPLACE FUNCTION henvalt.assert_provider_sending_enabled()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_enabled boolean;
BEGIN
  SELECT c.provider_sending_enabled
    INTO v_enabled
    FROM henvalt.provider_send_control c
   WHERE c.control_key = 'global'
   FOR SHARE;

  IF NOT FOUND OR v_enabled IS NOT TRUE THEN
    RAISE EXCEPTION 'HENVALT_PROVIDER_SENDING_DISABLED'
      USING ERRCODE = '42501';
  END IF;
END;
$function$;
CREATE SCHEMA fixture;
CREATE FUNCTION fixture.id(n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid $$;
INSERT INTO henvalt.provider_send_control VALUES('global',true);
INSERT INTO henvalt.country_code_registry VALUES('NZ',true);
INSERT INTO henvalt.tenants VALUES(fixture.id(1),'ACTIVE','{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"enabled":true,"eventType":"abandoned_checkout"}]}}}'),(fixture.id(2),'ACTIVE','{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"enabled":true,"eventType":"abandoned_checkout"}]}}}');
INSERT INTO henvalt.shopify_connections VALUES(fixture.id(11),fixture.id(1),true,NULL),(fixture.id(12),fixture.id(2),true,NULL);
INSERT INTO henvalt.customers VALUES
 (fixture.id(21),fixture.id(1),fixture.id(11),'a@example.invalid',true,jsonb_build_object('country_code','NZ','email_marketing_consent_state','subscribed','email_consent_source','shopify_customer_marketing_consent','consent_updated_at',now()::text)),
 (fixture.id(22),fixture.id(2),fixture.id(12),'b@example.invalid',true,jsonb_build_object('country_code','NZ','email_marketing_consent_state','subscribed','email_consent_source','shopify_customer_marketing_consent','consent_updated_at',now()::text));
INSERT INTO henvalt.checkouts VALUES(fixture.id(31),fixture.id(1),fixture.id(11),'{}'),(fixture.id(32),fixture.id(2),fixture.id(12),'{}');
INSERT INTO henvalt.canonical_events VALUES(fixture.id(41),fixture.id(1),fixture.id(11)),(fixture.id(42),fixture.id(2),fixture.id(12));
INSERT INTO henvalt.opportunities VALUES
 (fixture.id(51),fixture.id(1),fixture.id(11),fixture.id(21),fixture.id(31),fixture.id(41),'ABANDONED_CHECKOUT','ELIGIBLE',100,now()+interval '1 day'),
 (fixture.id(52),fixture.id(1),fixture.id(11),fixture.id(21),fixture.id(31),fixture.id(41),'ABANDONED_CHECKOUT','ELIGIBLE',100,now()+interval '1 day'),
 (fixture.id(53),fixture.id(2),fixture.id(12),fixture.id(22),fixture.id(32),fixture.id(42),'ABANDONED_CHECKOUT','ELIGIBLE',100,now()+interval '1 day');
