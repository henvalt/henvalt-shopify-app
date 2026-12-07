\set ON_ERROR_STOP on
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;

CREATE SCHEMA henvalt;
CREATE SCHEMA auth;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'service_role'::text $$;

CREATE TABLE henvalt.customers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  shopify_customer_id text,
  email text,
  email_consent boolean,
  created_at timestamptz DEFAULT now()
);
CREATE TABLE henvalt.email_suppressions (
  tenant_id uuid NOT NULL,
  customer_id uuid,
  email_normalized text,
  active boolean
);
CREATE TABLE henvalt.opportunities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  customer_id uuid NOT NULL
);
CREATE TABLE henvalt.recovery_interventions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  status text,
  delivery_frozen_at timestamptz
);
CREATE TABLE henvalt.delivery_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  intervention_id uuid,
  opportunity_id uuid,
  recipient_reference text,
  status text,
  provider_claimed_at timestamptz,
  channel text,
  provider text,
  generation_number integer,
  provider_egress_started_at timestamptz
);
CREATE TABLE henvalt.unsubscribe_tokens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  customer_id uuid,
  used_at timestamptz,
  token_hash text
);
CREATE TABLE henvalt.conversation_messages (id uuid);

CREATE OR REPLACE FUNCTION henvalt.apply_shopify_email_consent_update(
  p_tenant_id uuid, p_shopify_customer_id text, p_email text,
  p_email_consent boolean, p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE v_customer_id uuid;
BEGIN
  v_customer_id := henvalt.upsert_customer(
    p_tenant_id, p_shopify_customer_id, p_email, NULL, NULL, NULL,
    p_email_consent, NULL, NULL, COALESCE(p_metadata, '{}'::jsonb)
  );
  RETURN jsonb_build_object('customer_id', v_customer_id);
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.upsert_customer(
  p_tenant_id uuid, p_shopify_customer_id text, p_email text,
  p_phone text, p_first_name text, p_last_name text,
  p_email_consent boolean DEFAULT NULL,
  p_whatsapp_consent boolean DEFAULT NULL,
  p_sms_consent boolean DEFAULT NULL,
  p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS uuid LANGUAGE plpgsql AS $function$
DECLARE v_customer_id uuid;
BEGIN
  SELECT c.id INTO v_customer_id
    FROM henvalt.customers c
   WHERE c.tenant_id = p_tenant_id
     AND c.shopify_customer_id = p_shopify_customer_id
   ORDER BY c.created_at ASC LIMIT 1;
  RETURN v_customer_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.process_mailersend_inbound_reply(
  p_payload jsonb, p_raw_body_base64 text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant uuid;
  v_sender text;
BEGIN
  INSERT INTO henvalt.conversation_messages (
    id
  ) VALUES (gen_random_uuid());
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.process_mailersend_webhook_event(
  p_payload jsonb, p_raw_body_base64 text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant uuid;
  v_mid text;
  v_email text;
  v_type text;
BEGIN
  IF v_tenant IS NOT NULL AND v_mid IS NOT NULL THEN
    NULL;
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.unsubscribe_customer_by_token(p_token text)
RETURNS boolean LANGUAGE plpgsql AS $function$
DECLARE
  v_token_id uuid;
  v_tenant_id uuid;
  v_customer_id uuid;
  v_email text;
  v_used_at timestamptz;
BEGIN
  SELECT ut.id, ut.tenant_id, ut.customer_id, ut.used_at, c.email
    INTO v_token_id, v_tenant_id, v_customer_id, v_used_at, v_email
    FROM henvalt.unsubscribe_tokens ut
    JOIN henvalt.customers c
      ON c.id = ut.customer_id AND c.tenant_id = ut.tenant_id
   WHERE ut.token_hash = p_token
   LIMIT 1
   FOR UPDATE OF ut, c;

  IF v_token_id IS NULL THEN
    RETURN false;
  END IF;

  IF v_used_at IS NOT NULL THEN
    RETURN true;
  END IF;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.redact_shopify_customer_data(
  p_tenant_id uuid, p_shopify_customer_id text, p_customer_email text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $function$
declare
  v_email text := nullif(lower(trim(p_customer_email)), '');
begin
  RAISE NOTICE 'REDACTION_LOCK_HELD';
  PERFORM pg_sleep(1.5);
  DELETE FROM henvalt.email_suppressions
   WHERE tenant_id = p_tenant_id
     AND (lower(email_normalized) = v_email OR customer_id IN (
       SELECT c.id FROM henvalt.customers c
        WHERE c.tenant_id = p_tenant_id
          AND c.shopify_customer_id = p_shopify_customer_id
     ));
  DELETE FROM henvalt.customers
   WHERE tenant_id = p_tenant_id
     AND (shopify_customer_id = p_shopify_customer_id OR lower(email) = v_email);
  RETURN jsonb_build_object('matched', true);
end;
$function$;

CREATE OR REPLACE FUNCTION henvalt.evaluate_opportunity_communication_eligibility(
  p_tenant_id uuid, p_opportunity_id uuid
) RETURNS jsonb LANGUAGE sql STABLE AS $function$
  SELECT jsonb_build_object('allowed', true)
$function$;

CREATE OR REPLACE FUNCTION henvalt.mark_mailersend_provider_egress_started(
  p_tenant_id uuid, p_delivery_request_id uuid
) RETURNS boolean
LANGUAGE plpgsql AS $function$
DECLARE
  v_intervention_id uuid;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_request henvalt.delivery_requests%ROWTYPE;
BEGIN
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

  IF v_intervention.status <> 'SENDING' THEN
    RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_SENDABLE';
  END IF;
  RETURN true;
END;
$function$;

\i supabase/migrations/20261207120000_customer_communication_egress_lock.sql

DO $assert$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_functiondef('henvalt.apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity_pair' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_SHOPIFY_CONSENT_LOCK_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity_pair' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_UPSERT_LOCK_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.redact_shopify_customer_data(uuid,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity_set' IN v_definition) = 0
     OR position('lock_customer_communication_identity_set' IN v_definition)
        > position('RAISE NOTICE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_REDACTION_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.process_mailersend_inbound_reply(jsonb,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity(v_tenant, v_sender)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_INBOUND_LOCK_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.process_mailersend_webhook_event(jsonb,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity(v_tenant, v_email)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_WEBHOOK_LOCK_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.unsubscribe_customer_by_token(text)'::regprocedure)
    INTO v_definition;
  IF position('FOR UPDATE OF ut;' IN v_definition) = 0
     OR position('lock_customer_communication_identity(v_tenant_id, v_email)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_UNSUBSCRIBE_LOCK_ORDER_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.mark_mailersend_provider_egress_started(uuid,uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity(p_tenant_id, v_recipient_email)' IN v_definition) = 0
     OR position('FOR SHARE OF c' IN v_definition) = 0
     OR position('c.email_consent IS TRUE' IN v_definition) = 0
     OR position('FROM henvalt.email_suppressions es' IN v_definition) = 0
     OR position('evaluate_opportunity_communication_eligibility' IN v_definition) = 0
     OR NOT (
       position('lock_customer_communication_identity(p_tenant_id, v_recipient_email)' IN v_definition)
       < position('FOR SHARE OF c' IN v_definition)
       AND position('FOR SHARE OF c' IN v_definition)
       < position('SELECT * INTO v_intervention' IN v_definition)
     ) THEN
    RAISE EXCEPTION 'ASSERT_FINAL_EGRESS_ELIGIBILITY_OR_LOCK_ORDER_MISSING';
  END IF;

  IF has_function_privilege('anon', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ASSERT_LOCK_FUNCTION_ACL_INCORRECT';
  END IF;
END;
$assert$;

