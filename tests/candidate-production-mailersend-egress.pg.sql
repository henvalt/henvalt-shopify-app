\set ON_ERROR_STOP on
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;

CREATE SCHEMA henvalt;
CREATE SCHEMA auth;
CREATE SCHEMA extensions;
CREATE TYPE henvalt.opportunity_status AS ENUM ('DETECTED','ELIGIBLE','INELIGIBLE','SUPPRESSED','EXPIRED','CLOSED');
CREATE TYPE henvalt.event_class AS ENUM ('ABANDONMENT','BROWSE','CHECKOUT','ORDER','PAYMENT');
CREATE TYPE henvalt.intervention_status AS ENUM ('SCHEDULED','READY','SENDING','SENT','DELIVERED','SKIPPED','FAILED');
CREATE TYPE henvalt.delivery_state AS ENUM ('PENDING','ACCEPTED','DELIVERED','FAILED','REJECTED','UNKNOWN');
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'service_role'::text $$;

CREATE TABLE henvalt.customers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  shopify_customer_id text,
  email text,
  email_consent boolean,
  created_at timestamptz DEFAULT now()
);
CREATE TABLE henvalt.tenants (
  id uuid PRIMARY KEY,
  status text,
  settings jsonb
);
CREATE TABLE henvalt.shopify_connections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  shop_domain text,
  active boolean
);
CREATE TABLE henvalt.billing_accounts (
  tenant_id uuid PRIMARY KEY,
  status text,
  test_mode boolean NOT NULL DEFAULT false,
  currency char(3) NOT NULL DEFAULT 'USD',
  activated_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  usage_cap_amount numeric(18,2) NOT NULL DEFAULT 100,
  monthly_email_limit integer NOT NULL DEFAULT 2000
);
CREATE TABLE henvalt.billing_measurements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  currency char(3) NOT NULL,
  henvalt_fee numeric(18,2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL
);
INSERT INTO henvalt.tenants(id,status,settings)
VALUES('00000000-0000-0000-0000-000000000001','ACTIVE','{}'::jsonb);
INSERT INTO henvalt.billing_accounts(tenant_id,status)
VALUES('00000000-0000-0000-0000-000000000001','ACTIVE');
CREATE TABLE henvalt.email_usage_measurements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  delivery_attempt_id uuid,
  billable_units integer,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX email_usage_measurements_delivery_attempt_id_key
  ON henvalt.email_usage_measurements(delivery_attempt_id);
CREATE TABLE henvalt.communication_jurisdiction_policies (
  country_code text PRIMARY KEY,
  policy_profile text,
  enabled boolean
);
CREATE TABLE henvalt.country_code_registry (
  country_code text PRIMARY KEY,
  registry_source text NOT NULL,
  registry_version text NOT NULL,
  enabled boolean NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO henvalt.communication_jurisdiction_policies(country_code,policy_profile,enabled)
VALUES('US','DEFAULT',true);
INSERT INTO henvalt.country_code_registry(country_code,registry_source,registry_version,enabled)
VALUES('US','fixture','v1',true);
GRANT SELECT, INSERT, UPDATE, DELETE ON henvalt.billing_accounts TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON henvalt.email_usage_measurements TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON henvalt.communication_jurisdiction_policies TO service_role;

CREATE TABLE henvalt.canonical_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  idempotency_key text,
  event_type text,
  source text,
  session_reference text
);
CREATE TABLE henvalt.checkouts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  shopify_checkout_id text,
  customer_id uuid,
  checkout_token text,
  session_reference text,
  email text,
  total_value numeric,
  currency character(3),
  status text,
  metadata jsonb,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);
CREATE TABLE henvalt.sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  customer_id uuid,
  session_reference text,
  first_seen_at timestamptz,
  last_seen_at timestamptz
);
CREATE TABLE henvalt.session_aliases (
  tenant_id uuid,
  alias_reference text,
  session_reference text,
  PRIMARY KEY(tenant_id,alias_reference)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON henvalt.session_aliases TO service_role;
CREATE TABLE henvalt.recovery_interventions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  opportunity_id uuid,
  status henvalt.intervention_status,
  updated_at timestamptz DEFAULT now(),
  delivery_frozen_at timestamptz
);
CREATE TABLE henvalt.webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  topic text,
  processing_status text,
  payload jsonb,
  metadata jsonb,
  received_at timestamptz DEFAULT now()
);
CREATE TABLE henvalt.orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid,
  customer_id uuid,
  checkout_id uuid,
  financial_status text,
  cancelled_at timestamptz,
  ordered_at timestamptz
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
CREATE TABLE henvalt.delivery_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  delivery_request_id uuid NOT NULL,
  attempt_number integer NOT NULL DEFAULT 1,
  provider text,
  provider_message_id text,
  provider_status_code integer,
  state henvalt.delivery_state,
  error_class text,
  retryable boolean,
  provider_response jsonb,
  attempted_at timestamptz DEFAULT now(),
  UNIQUE (delivery_request_id, attempt_number)
);
-- Deliberately model an over-permissive pre-migration grant. The candidate
-- migration must revoke this so the patched SECURITY DEFINER RPC is the only
-- path that can create usage-bearing delivery attempts.
GRANT SELECT, INSERT, UPDATE, DELETE ON henvalt.delivery_attempts TO service_role;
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
    PERFORM 1 FROM henvalt.delivery_requests
     WHERE tenant_id=v_tenant
     FOR UPDATE;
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

CREATE OR REPLACE FUNCTION henvalt.get_mailersend_token_for_delivery(
  p_tenant_id uuid, p_delivery_request_id uuid
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, henvalt, vault, pg_temp AS $function$
DECLARE
  v_secret_ref text;
  v_token text;
  v_claimed_id uuid;
  v_verified_domain text;
  v_sender_domain text;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_IDENTITY_REQUIRED';
  END IF;

  UPDATE henvalt.delivery_requests dr
     SET provider_claimed_at = clock_timestamp()
   WHERE dr.id = p_delivery_request_id
     AND dr.tenant_id = p_tenant_id
     AND dr.status = 'UNKNOWN'
     AND dr.channel = 'EMAIL'
     AND lower(COALESCE(dr.provider, '')) = 'mailersend'
     AND dr.provider_claimed_at IS NULL
     AND EXISTS (
       SELECT 1
         FROM henvalt.opportunities o
         JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id
        WHERE o.id=dr.opportunity_id
          AND o.tenant_id=dr.tenant_id
          AND c.email_consent IS TRUE
          AND COALESCE((henvalt.evaluate_opportunity_communication_eligibility(dr.tenant_id,o.id)->>'allowed')::boolean,false)
          AND lower(COALESCE(c.email,''))=lower(dr.recipient_reference)
          AND NOT EXISTS (
            SELECT 1 FROM henvalt.email_suppressions es
             WHERE es.tenant_id=o.tenant_id AND es.active IS TRUE
               AND (es.customer_id=c.id OR lower(es.email_normalized)=lower(dr.recipient_reference))
          )
     )
  RETURNING dr.id INTO v_claimed_id;

  IF v_claimed_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_PROVIDER_ATTEMPT_ALREADY_CLAIMED_OR_UNAUTHORIZED';
  END IF;
  v_token := 'synthetic-token-never-sent';
  RAISE NOTICE 'PRODUCTION_EGRESS_LOCK_HELD';
  PERFORM pg_sleep(1.5);
  RETURN v_token;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.prepare_one_off_test_delivery(
  p_opportunity_id uuid, p_recipient text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id constant uuid := '00000000-0000-0000-0000-000000000001';
  v_allowed_opportunity_id constant uuid := '00000000-0000-0000-0000-000000000003';
  v_allowed_recipient constant text := 'production-egress-race@example.test';
BEGIN
  IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id
     OR lower(btrim(COALESCE(p_recipient,''))) <> v_allowed_recipient THEN
    RETURN jsonb_build_object('can_send',false);
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.reauthorize_one_off_test_delivery(
  p_delivery_request_id uuid, p_recipient text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id constant uuid := '00000000-0000-0000-0000-000000000001';
  v_allowed_recipient constant text := 'production-egress-race@example.test';
BEGIN
  IF lower(btrim(COALESCE(p_recipient,''))) <> v_allowed_recipient
     OR p_delivery_request_id IS NULL THEN
    RETURN jsonb_build_object('can_send',false);
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.suppress_customer_recovery(
  p_tenant_id uuid, p_customer_id uuid, p_reason text DEFAULT 'email_consent_revoked'
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_rejected_deliveries integer := 0;
BEGIN
  UPDATE henvalt.opportunities o SET status='SUPPRESSED' WHERE o.tenant_id=p_tenant_id;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.apply_eligibility(
  p_opportunity_id uuid, p_status henvalt.opportunity_status
) RETURNS boolean LANGUAGE plpgsql AS $function$
DECLARE
  v_updated integer;
BEGIN
  UPDATE henvalt.opportunities SET id=id WHERE id=p_opportunity_id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.project_order_from_event(p_event_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id uuid;
  v_order_id text;
  v_existing uuid;
  v_email text;
BEGIN
  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Canonical event not found';
  END IF;
  v_order_id := 'fixture-order';
  IF v_existing IS NOT NULL THEN
    UPDATE henvalt.orders SET financial_status='paid' WHERE id=v_existing;
  END IF;
  RETURN v_existing;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.stop_recovery_after_order(p_attribution_id uuid)
RETURNS boolean LANGUAGE plpgsql AS $function$
DECLARE
  v_order_id uuid;
  v_tenant_id uuid;
  v_should_mark_recovered boolean := false;
BEGIN
  IF v_order_id IS NULL THEN
    RETURN false;
  END IF;
  UPDATE henvalt.recovery_interventions
     SET status='CANCELLED'
   WHERE id=p_attribution_id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.reconcile_deferred_payment_webhooks(p_limit integer DEFAULT 10)
RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_event record;
  v_order record;
  v_error text;
BEGIN
  FOR v_event IN
    SELECT w.id, w.tenant_id, w.payload, w.metadata
      FROM henvalt.webhook_events w
     WHERE w.topic = 'order_transactions/create'
       AND w.processing_status = 'FAILED'
       AND COALESCE((w.metadata->>'payment_reconciliation_pending')::boolean, false) IS TRUE
       AND COALESCE(NULLIF(w.metadata->>'payment_reconciliation_next_at','')::timestamptz, now()) <= now()
     ORDER BY w.received_at ASC
     FOR UPDATE SKIP LOCKED
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit,10),100))
  LOOP
      IF v_order.checkout_id IS NOT NULL THEN
        UPDATE henvalt.orders SET checkout_id=v_order.checkout_id WHERE id=v_order.id;
      END IF;
  END LOOP;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.deactivate_shopify_connection_on_uninstall(
  p_tenant_id uuid, p_shop_domain text, p_webhook_event_id uuid, p_correlation_id uuid
) RETURNS jsonb LANGUAGE plpgsql AS $function$
BEGIN
  update henvalt.shopify_connections
     set active = false, updated_at = now()
   where tenant_id = p_tenant_id;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_update_app_preferences(
  p_shop_domain text, p_section text, p_patch jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_conn record;
  v_tenant record;
BEGIN
  select * into v_conn from henvalt.shopify_connections
  where shop_domain = lower(trim(p_shop_domain)) and active = true limit 1;
  if not found then return jsonb_build_object('updated',false); end if;
  select * into v_tenant from henvalt.tenants where id = v_conn.tenant_id and status = 'ACTIVE' for update;
  return '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_update_sender_profile(
  p_shop_domain text, p_profile jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_shop text := lower(trim(p_shop_domain));
  v_tenant henvalt.tenants%ROWTYPE;
BEGIN
  SELECT t.* INTO v_tenant
  FROM henvalt.shopify_connections sc JOIN henvalt.tenants t ON t.id=sc.tenant_id
  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status='ACTIVE'
  FOR UPDATE OF t;
  RETURN '{}'::jsonb;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.configure_mailersend_provider(
  p_tenant_id uuid, p_api_token text, p_sender_email text,
  p_from_name text, p_reply_to text, p_domain_name text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
BEGIN
  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||':mailersend',0));
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.configure_mailersend_global_provider(
  p_tenant_id uuid, p_sender_email text, p_from_name text,
  p_reply_to text, p_verified_domain text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
BEGIN
  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text || ':mailersend-global', 0));
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_set_billing_status(
  p_shop_domain text, p_subscription_id text, p_status text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id uuid;
BEGIN
  SELECT tenant_id INTO v_tenant_id FROM henvalt.shopify_connections WHERE shop_domain=p_shop_domain;
  UPDATE henvalt.billing_accounts SET status=p_status WHERE tenant_id=v_tenant_id;
  RETURN '{}'::jsonb;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.control_plane_disconnect_shop(
  p_shop_domain text, p_webhook_event_id uuid, p_correlation_id uuid
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_shop text := lower(btrim(coalesce(p_shop_domain, '')));
  v_connection record;
BEGIN
  SELECT sc.id, sc.tenant_id, sc.active
    INTO v_connection
    FROM henvalt.shopify_connections sc
   WHERE lower(sc.shop_domain) = v_shop
   LIMIT 1
   FOR UPDATE;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_sync_billing_account(
  p_shop_domain text, p_account jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id uuid;
BEGIN
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'No active HENVALT tenant for shop' USING ERRCODE = '42501'; END IF;
  INSERT INTO henvalt.billing_accounts(tenant_id,status) VALUES(v_tenant_id,'ACTIVE');
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_store_shopify_identity_suggestion(
  p_shop_domain text, p_suggestion jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE v_tenant henvalt.tenants%ROWTYPE;
BEGIN
  SELECT t.* INTO v_tenant
  FROM henvalt.shopify_connections sc
  JOIN henvalt.tenants t ON t.id=sc.tenant_id
  WHERE lower(sc.shop_domain)=lower(trim(p_shop_domain))
    AND sc.active IS TRUE AND t.status='ACTIVE'
  FOR UPDATE OF t;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('stored',false,'reason','active_shop_connection_not_found');
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.authorize_delivery_request(
  p_tenant_id uuid, p_delivery_request_id uuid, p_intervention_id uuid,
  p_recovery_id uuid, p_opportunity_id uuid, p_recipient text, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_status text;
  v_request record;
BEGIN
  SELECT status INTO v_tenant_status FROM henvalt.tenants WHERE id = p_tenant_id;
  SELECT * INTO v_request FROM henvalt.delivery_requests
  WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id FOR UPDATE;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.redact_shopify_shop_data(p_privacy_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant_id uuid;
BEGIN
  delete from henvalt.tenants where id=v_tenant_id;
  RETURN '{}'::jsonb;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.recover_stale_interventions(p_stale_after_seconds integer DEFAULT 900)
RETURNS integer LANGUAGE plpgsql AS $function$
DECLARE
  v_count integer;
BEGIN
  UPDATE henvalt.recovery_interventions ri
     SET status='READY', updated_at=now()
   WHERE ri.status='SENDING';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.upsert_checkout(
  p_tenant_id uuid, p_shopify_checkout_id text, p_customer_id uuid,
  p_checkout_token text, p_session_reference text, p_email text,
  p_total_value numeric, p_currency character, p_status text, p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS uuid LANGUAGE plpgsql AS $function$
DECLARE v_checkout_id uuid;
BEGIN
  INSERT INTO henvalt.checkouts (
    tenant_id, shopify_checkout_id, customer_id, checkout_token,
    session_reference, email, total_value, currency, status, metadata
  ) VALUES (
    p_tenant_id, p_shopify_checkout_id, p_customer_id, p_checkout_token,
    p_session_reference, p_email, p_total_value, p_currency, p_status, p_metadata
  ) RETURNING id INTO v_checkout_id;
  RETURN v_checkout_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.bind_session_alias(
  p_tenant_id uuid, p_alias_reference text, p_session_reference text
) RETURNS uuid LANGUAGE plpgsql AS $function$
DECLARE v_session_id uuid;
BEGIN
  insert into henvalt.sessions (
    tenant_id, customer_id, session_reference, first_seen_at, last_seen_at
  ) values (p_tenant_id, null, p_session_reference, now(), now())
  returning id into v_session_id;
  RETURN v_session_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.upsert_canonical_event(
  p_tenant_id uuid, p_webhook_event_id uuid, p_event_type text,
  p_event_class henvalt.event_class, p_source text, p_source_event_id text,
  p_customer_reference text, p_email text, p_anonymous_reference text,
  p_session_reference text, p_occurred_at timestamptz, p_value_at_risk numeric,
  p_currency character, p_payload jsonb, p_metadata jsonb, p_idempotency_key text,
  p_correlation_id uuid DEFAULT NULL
) RETURNS TABLE(event_id uuid,is_duplicate boolean) LANGUAGE plpgsql AS $function$
DECLARE
  v_existing uuid;
  v_correlation uuid;
BEGIN
  SELECT id INTO v_existing FROM henvalt.canonical_events
   WHERE tenant_id=p_tenant_id AND idempotency_key=p_idempotency_key;
  IF v_existing IS NOT NULL THEN
    event_id := v_existing;
    is_duplicate := true;
    RETURN NEXT;
    RETURN;
  END IF;
  v_correlation := COALESCE(p_correlation_id, gen_random_uuid());
  INSERT INTO henvalt.canonical_events(tenant_id,idempotency_key,event_type,source,session_reference)
  VALUES(p_tenant_id,p_idempotency_key,p_event_type,p_source,p_session_reference)
  RETURNING id INTO event_id;
  is_duplicate := false;
  RETURN NEXT;
END;
$function$;


CREATE OR REPLACE FUNCTION henvalt.resolve_intervention_send_failure(
  p_intervention_id uuid, p_final_status henvalt.intervention_status, p_reason text
) RETURNS boolean LANGUAGE plpgsql AS $function$
DECLARE
  v_intervention henvalt.recovery_interventions%ROWTYPE;
BEGIN
  SELECT * INTO v_intervention
    FROM henvalt.recovery_interventions
   WHERE id = p_intervention_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Intervention not found: %', p_intervention_id; END IF;
  IF v_intervention.status <> 'SENDING' THEN RETURN v_intervention.status = p_final_status; END IF;
  UPDATE henvalt.recovery_interventions SET status=p_final_status,updated_at=now()
   WHERE id=p_intervention_id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.measure_billing_entry(
  p_ledger_entry_id uuid,
  p_henvalt_percentage numeric
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
AS $function$
DECLARE
  v_tenant_id uuid;
  v_amount numeric(18,2);
  v_currency char(3);
  v_billable boolean;
  v_created_at timestamptz;
BEGIN
  SELECT tenant_id, amount, currency, billable, created_at
    INTO v_tenant_id, v_amount, v_currency, v_billable, v_created_at
    FROM henvalt.revenue_ledger
   WHERE id = p_ledger_entry_id
   FOR UPDATE;

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Ledger entry not found';
  END IF;
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.measure_email_usage_after_attempt()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'henvalt', 'pg_temp'
AS $function$
BEGIN
  IF NEW.state NOT IN ('ACCEPTED','DELIVERED','UNKNOWN') THEN
    RETURN NEW;
  END IF;
  INSERT INTO henvalt.email_usage_measurements(
    tenant_id,delivery_attempt_id,billable_units,created_at
  ) VALUES (NEW.tenant_id,NEW.id,1,NEW.attempted_at)
  ON CONFLICT (delivery_attempt_id) DO NOTHING;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER measure_email_usage_after_attempt
AFTER INSERT ON henvalt.delivery_attempts
FOR EACH ROW
EXECUTE FUNCTION henvalt.measure_email_usage_after_attempt();

CREATE OR REPLACE FUNCTION henvalt.record_delivery_result(
  p_delivery_request_id uuid, p_provider text, p_provider_message_id text,
  p_provider_status_code integer, p_state henvalt.delivery_state,
  p_error_class text, p_retryable boolean, p_provider_response jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
AS $function$
DECLARE
  v_tenant_id uuid;
  v_attempt_number integer;
  v_attempt_id uuid;
BEGIN
  IF p_state IS NULL THEN
    RAISE EXCEPTION 'Delivery state is required';
  END IF;
  SELECT tenant_id INTO v_tenant_id
    FROM henvalt.delivery_requests
   WHERE id=p_delivery_request_id
   FOR UPDATE;
  SELECT COALESCE(MAX(attempt_number),0)+1 INTO v_attempt_number
    FROM henvalt.delivery_attempts
   WHERE delivery_request_id=p_delivery_request_id;
  INSERT INTO henvalt.delivery_attempts(
    id,tenant_id,delivery_request_id,attempt_number,provider,
    provider_message_id,provider_status_code,state,error_class,
    retryable,provider_response,attempted_at
  ) VALUES (
    gen_random_uuid(),v_tenant_id,p_delivery_request_id,v_attempt_number,
    p_provider,p_provider_message_id,p_provider_status_code,p_state,
    p_error_class,p_retryable,COALESCE(p_provider_response,'{}'::jsonb),now()
  ) RETURNING id INTO v_attempt_id;
  RETURN v_attempt_id;
END;
$function$;

\ir ../supabase/migrations/20261207140000_production_mailersend_token_egress_lock.sql

DO $assert$
DECLARE
  v_definition text;
  v_lock_pos integer;
  v_customer_lock_pos integer;
  v_update_pos integer;
BEGIN
  IF has_table_privilege('service_role','henvalt.billing_accounts','INSERT')
     OR has_table_privilege('service_role','henvalt.billing_accounts','UPDATE')
     OR has_table_privilege('service_role','henvalt.billing_accounts','DELETE')
     OR NOT has_table_privilege('service_role','henvalt.billing_accounts','SELECT') THEN
    RAISE EXCEPTION 'ASSERT_BILLING_ACCOUNTS_DIRECT_DML_NOT_REVOKED';
  END IF;
  IF has_table_privilege('service_role','henvalt.session_aliases','INSERT')
     OR has_table_privilege('service_role','henvalt.session_aliases','UPDATE')
     OR has_table_privilege('service_role','henvalt.session_aliases','DELETE')
     OR NOT has_table_privilege('service_role','henvalt.session_aliases','SELECT') THEN
    RAISE EXCEPTION 'ASSERT_SESSION_ALIAS_DIRECT_DML_NOT_REVOKED';
  END IF;
  IF NOT has_table_privilege('service_role','henvalt.email_usage_measurements','INSERT')
     OR NOT has_table_privilege('service_role','henvalt.email_usage_measurements','UPDATE')
     OR NOT has_table_privilege('service_role','henvalt.email_usage_measurements','DELETE') THEN
    RAISE EXCEPTION 'ASSERT_EMAIL_USAGE_EXISTING_DML_GRANTS_CHANGED';
  END IF;
  IF NOT has_table_privilege('service_role','henvalt.communication_jurisdiction_policies','INSERT')
     OR NOT has_table_privilege('service_role','henvalt.communication_jurisdiction_policies','UPDATE')
     OR NOT has_table_privilege('service_role','henvalt.communication_jurisdiction_policies','DELETE') THEN
    RAISE EXCEPTION 'ASSERT_JURISDICTION_POLICY_EXISTING_DML_GRANTS_CHANGED';
  END IF;

  IF (SELECT count(*) FROM pg_trigger
       WHERE NOT tgisinternal
         AND tgname IN ('email_usage_measurements_mailersend_egress_lock')) <> 1
     OR position('lock_tenant_mailersend_egress' IN
          pg_get_functiondef('henvalt.guard_tenant_mailersend_egress()'::regprocedure)) = 0
     OR NOT EXISTS (
       SELECT 1 FROM pg_trigger
        WHERE tgrelid='henvalt.email_usage_measurements'::regclass
          AND tgname='email_usage_measurements_mailersend_egress_lock'
          AND NOT tgisinternal
     ) THEN
    RAISE EXCEPTION 'ASSERT_TENANT_EGRESS_GUARD_TRIGGER_MISSING';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
     WHERE tgrelid='henvalt.communication_jurisdiction_policies'::regclass
       AND tgname='communication_jurisdiction_policy_egress_lock'
       AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'ASSERT_GLOBAL_JURISDICTION_POLICY_TRIGGER_MISSING';
  END IF;
  IF position('henvalt:mailer-send-global-eligibility' IN
       pg_get_functiondef('henvalt.guard_communication_jurisdiction_policy_egress()'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'ASSERT_GLOBAL_JURISDICTION_POLICY_LOCK_KEY_MISSING';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
     WHERE tgrelid='henvalt.country_code_registry'::regclass
       AND tgname='country_code_registry_mailersend_egress_lock'
       AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'ASSERT_COUNTRY_REGISTRY_GLOBAL_LOCK_TRIGGER_MISSING';
  END IF;

  SELECT pg_get_functiondef('henvalt.get_mailersend_token_for_delivery(uuid,uuid)'::regprocedure)
    INTO v_definition;
  v_lock_pos := position('lock_customer_communication_identity(p_tenant_id, v_recipient_email)' IN v_definition);
  v_customer_lock_pos := position('FOR SHARE OF c' IN v_definition);
  v_update_pos := position('UPDATE henvalt.delivery_requests dr' IN v_definition);
  IF position('henvalt:mailer-send-global-eligibility' IN v_definition) = 0
     OR position('henvalt:mailer-send-tenant:' IN v_definition) = 0
     OR position('pg_advisory_xact_lock_shared' IN v_definition) = 0
     OR NOT (
       position('henvalt:mailer-send-global-eligibility' IN v_definition)
       < position('henvalt:mailer-send-tenant:' IN v_definition)
       AND position('henvalt:mailer-send-tenant:' IN v_definition) < v_lock_pos
     ) THEN
    RAISE EXCEPTION 'ASSERT_PRODUCTION_TOKEN_GLOBAL_TENANT_RECIPIENT_LOCK_ORDER_MISSING';
  END IF;
  IF v_lock_pos = 0 OR v_customer_lock_pos = 0 OR v_update_pos = 0
     OR NOT (v_lock_pos < v_customer_lock_pos AND v_customer_lock_pos < v_update_pos) THEN
    RAISE EXCEPTION 'ASSERT_PRODUCTION_TOKEN_EGRESS_LOCK_ORDER_MISSING';
  END IF;
  IF position('reserve_mailersend_email_usage_slot(' IN v_definition) = 0
     OR position('reserve_mailersend_email_usage_slot(' IN v_definition)
        > v_update_pos THEN
    RAISE EXCEPTION 'ASSERT_FINAL_TOKEN_MONTHLY_USAGE_RESERVATION_MISSING';
  END IF;
  IF position('AND lower(btrim(dr.recipient_reference)) = v_recipient_email' IN v_definition) = 0
     OR position('AND dr.opportunity_id = v_opportunity_id' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_PRODUCTION_TOKEN_IDENTITY_RECHECK_MISSING';
  END IF;
  IF position('evaluate_opportunity_communication_eligibility' IN v_definition) = 0
     OR position('c.email_consent IS TRUE' IN v_definition) = 0
     OR position('FROM henvalt.email_suppressions es' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_PRODUCTION_TOKEN_ELIGIBILITY_CHECKS_LOST';
  END IF;
  IF position('assert_mailersend_delivery_entitlement' IN
       pg_get_functiondef('henvalt.assert_mailersend_delivery_entitlement(uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'ASSERT_FINAL_BILLING_ENTITLEMENT_HELPER_MISSING';
  END IF;

  IF position('v_account.status = ''ACTIVE''' IN
       pg_get_functiondef('henvalt.assert_mailersend_delivery_entitlement(uuid)'::regprocedure)) = 0
     OR position('v_account.usage_cap_amount' IN
       pg_get_functiondef('henvalt.assert_mailersend_delivery_entitlement(uuid)'::regprocedure)) = 0
     OR position('v_account.monthly_email_limit' IN
       pg_get_functiondef('henvalt.assert_mailersend_delivery_entitlement(uuid)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'ASSERT_FINAL_BILLING_STATUS_OR_USAGE_LIMIT_CHECK_MISSING';
  END IF;

  IF to_regprocedure('henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)') IS NULL
     OR has_function_privilege('anon','henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)','EXECUTE')
     OR has_function_privilege('authenticated','henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)','EXECUTE')
     OR has_function_privilege('service_role','henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)','EXECUTE')
     OR has_table_privilege('service_role','henvalt.mailersend_email_usage_reservations','INSERT')
     OR has_table_privilege('service_role','henvalt.mailersend_email_usage_reservations','UPDATE')
     OR has_table_privilege('service_role','henvalt.mailersend_email_usage_reservations','DELETE') THEN
    RAISE EXCEPTION 'ASSERT_MONTHLY_USAGE_RESERVATION_TABLE_OR_RPC_ACL_INVALID';
  END IF;

  SELECT pg_get_functiondef(
    'henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)'::regprocedure
  ) INTO v_definition;
  IF position('lock_tenant_mailersend_egress(v_tenant_id)' IN v_definition) = 0
     OR position('mailer-send-usage-reservation:' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress(v_tenant_id)' IN v_definition)
        > position('FOR UPDATE' IN v_definition)
     OR position('UPDATE henvalt.mailersend_email_usage_reservations' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_DELIVERY_RESULT_USAGE_RESERVATION_LOCK_OR_STATE_PATCH_MISSING';
  END IF;

  IF position('mark_mailersend_provider_egress_started' IN v_definition) > 0 THEN
    RAISE EXCEPTION 'ASSERT_STAGING_MARKER_LEAKED_INTO_PRODUCTION_CANDIDATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.process_mailersend_webhook_event(jsonb,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress(v_tenant)' IN v_definition) = 0
     OR position('lock_customer_communication_identity(v_tenant, v_email)' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress(v_tenant)' IN v_definition)
        > position('lock_customer_communication_identity(v_tenant, v_email)' IN v_definition)
     OR position('lock_tenant_mailersend_egress(v_tenant)' IN v_definition)
        > position('FOR UPDATE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_MAILERSEND_WEBHOOK_TENANT_RECIPIENT_LOCK_ORDER_MISSING';
  END IF;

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
        > position('REDACTION_LOCK_HELD' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_REDACTION_LOCK_MISSING_OR_LATE';
  END IF;

  IF has_function_privilege('anon', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'henvalt.lock_customer_communication_identity(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ASSERT_LOCK_FUNCTION_ACL_INCORRECT';
  END IF;

  SELECT pg_get_functiondef('henvalt.prepare_one_off_test_delivery(uuid,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_ONE_OFF_PREPARE_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.reauthorize_one_off_test_delivery(uuid,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('IF lower(btrim(COALESCE(p_recipient' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_ONE_OFF_REAUTHORIZE_LOCK_MISSING_OR_LATE';
  END IF;

  IF to_regprocedure('henvalt.lock_tenant_mailersend_egress(uuid)') IS NULL
     OR has_function_privilege('anon', 'henvalt.lock_tenant_mailersend_egress(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'henvalt.lock_tenant_mailersend_egress(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ASSERT_TENANT_EGRESS_LOCK_HELPER_OR_ACL_INVALID';
  END IF;

  SELECT pg_get_functiondef('henvalt.suppress_customer_recovery(uuid,uuid,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('UPDATE henvalt.opportunities' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_SUPPRESS_CUSTOMER_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('UPDATE henvalt.opportunities' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_APPLY_ELIGIBILITY_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.project_order_from_event(uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity_pair' IN v_definition) = 0
     OR position('lock_customer_communication_identity_pair' IN v_definition)
        > position('UPDATE henvalt.orders' IN v_definition)
     OR position('SELECT lower(c.email) INTO v_existing_email' IN v_definition) = 0
     OR position('SELECT lower(c.email) INTO v_existing_email' IN v_definition)
        > position('lock_customer_communication_identity_pair' IN v_definition)
     OR position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('v_order_id :=' IN v_definition)
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('lock_customer_communication_identity_pair' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_ORDER_PROJECTION_RECIPIENT_OR_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.stop_recovery_after_order(uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('UPDATE henvalt.recovery_interventions' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_STOP_RECOVERY_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.reconcile_deferred_payment_webhooks(integer)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('UPDATE henvalt.orders' IN v_definition)
     OR position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('FOR v_event IN' IN v_definition)
     OR position('ANY(v_locked_tenant_ids)' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_DEFERRED_PAYMENT_TENANT_OR_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.deactivate_shopify_connection_on_uninstall(uuid,text,uuid,uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('update henvalt.shopify_connections' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_UNINSTALL_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_update_app_preferences(text,text,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('for update' IN lower(v_definition)) THEN
    RAISE EXCEPTION 'ASSERT_APP_PREFERENCES_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_update_sender_profile(text,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('FOR UPDATE OF t' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_SENDER_PROFILE_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.configure_mailersend_provider(uuid,text,text,text,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('pg_advisory_xact_lock' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_MAILERSEND_PROVIDER_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.configure_mailersend_global_provider(uuid,text,text,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('pg_advisory_xact_lock' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_MAILERSEND_GLOBAL_PROVIDER_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_set_billing_status(text,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('UPDATE henvalt.billing_accounts' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_BILLING_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_disconnect_shop(text,uuid,uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('FOR UPDATE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_DISCONNECT_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_sync_billing_account(text,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('INSERT INTO henvalt.billing_accounts' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_BILLING_SYNC_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.control_plane_store_shopify_identity_suggestion(text,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('FOR UPDATE OF t' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_IDENTITY_SUGGESTION_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('FOR UPDATE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_AUTHORIZE_DELIVERY_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.redact_shopify_shop_data(uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('delete from henvalt.tenants' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_SHOP_REDACTION_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.recover_stale_interventions(integer)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity_set' IN v_definition) = 0
     OR position('lock_customer_communication_identity_set' IN v_definition)
        > position('UPDATE henvalt.recovery_interventions ri' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_STALE_INTERVENTION_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('INSERT INTO henvalt.checkouts' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_CHECKOUT_UPSERT_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.bind_session_alias(uuid,text,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('insert into henvalt.sessions' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_SESSION_ALIAS_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamp with time zone,numeric,character,jsonb,jsonb,text,uuid)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress' IN v_definition)
        > position('INSERT INTO henvalt.canonical_events' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_PIXEL_EVENT_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.measure_billing_entry(uuid,numeric)'::regprocedure)
    INTO v_definition;
  IF position('lock_tenant_mailersend_egress(v_tenant_id)' IN v_definition) = 0
     OR position('lock_tenant_mailersend_egress(v_tenant_id)' IN v_definition)
        > position('FOR UPDATE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_BILLING_MEASUREMENT_TENANT_LOCK_MISSING_OR_LATE';
  END IF;

  SELECT pg_get_functiondef('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)'::regprocedure)
    INTO v_definition;
  IF position('lock_customer_communication_identity' IN v_definition) = 0
     OR position('lock_customer_communication_identity' IN v_definition)
        > position('FOR UPDATE' IN v_definition) THEN
    RAISE EXCEPTION 'ASSERT_FAILURE_RESOLUTION_RECIPIENT_LOCK_MISSING_OR_LATE';
  END IF;
END;
$assert$;


DO $billing_entitlement$
DECLARE
  v_denied boolean;
BEGIN
  -- Active account with available limits is accepted.
  PERFORM henvalt.assert_mailersend_delivery_entitlement(
    '00000000-0000-0000-0000-000000000001'
  );

  -- A cancellation committed before final token release must deny.
  UPDATE henvalt.billing_accounts SET status='CANCELLED'
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';
  v_denied := false;
  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(
      '00000000-0000-0000-0000-000000000001'
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN RAISE EXCEPTION 'ASSERT_CANCELLED_BILLING_ACCOUNT_NOT_DENIED'; END IF;

  UPDATE henvalt.billing_accounts SET status='ACTIVE', usage_cap_amount=100,
    monthly_email_limit=2000
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';

  -- The current 30-day recovered-fee cap must be rechecked at token release.
  INSERT INTO henvalt.billing_measurements(tenant_id,currency,henvalt_fee,status)
  VALUES('00000000-0000-0000-0000-000000000001','USD',100,'MEASURED');
  v_denied := false;
  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(
      '00000000-0000-0000-0000-000000000001'
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN RAISE EXCEPTION 'ASSERT_USAGE_FEE_CAP_NOT_DENIED'; END IF;
  DELETE FROM henvalt.billing_measurements;

  -- The current monthly email ceiling must also be rechecked.
  UPDATE henvalt.billing_accounts SET usage_cap_amount=1000, monthly_email_limit=1
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';
  INSERT INTO henvalt.email_usage_measurements(tenant_id,delivery_attempt_id,billable_units)
  VALUES(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000099',
    1
  );
  v_denied := false;
  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(
      '00000000-0000-0000-0000-000000000001'
    );
  EXCEPTION WHEN insufficient_privilege THEN
    v_denied := true;
  END;
  IF NOT v_denied THEN RAISE EXCEPTION 'ASSERT_MONTHLY_EMAIL_LIMIT_NOT_DENIED'; END IF;
  DELETE FROM henvalt.email_usage_measurements;
  UPDATE henvalt.billing_accounts SET monthly_email_limit=2000
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';
END;
$billing_entitlement$;



INSERT INTO henvalt.delivery_requests(
  id,tenant_id,recipient_reference,status,channel,provider,provider_claimed_at
) VALUES (
  '00000000-0000-0000-0000-000000000005',
  '00000000-0000-0000-0000-000000000001',
  'usage-reservation@example.test','UNKNOWN','EMAIL','mailersend',NULL
);
UPDATE henvalt.billing_accounts
   SET status='ACTIVE', usage_cap_amount=1000, monthly_email_limit=2000
 WHERE tenant_id='00000000-0000-0000-0000-000000000001';
DELETE FROM henvalt.billing_measurements;
DELETE FROM henvalt.email_usage_measurements;
DELETE FROM henvalt.mailersend_email_usage_reservations;
UPDATE henvalt.delivery_requests
   SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='00000000-0000-0000-0000-000000000005';
CREATE TEMP TABLE usage_test_attempt(id uuid);

DO $reserve_initial$
DECLARE
  v_ok boolean;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM henvalt.delivery_requests dr
     WHERE dr.id='00000000-0000-0000-0000-000000000005'
       AND dr.tenant_id='00000000-0000-0000-0000-000000000001'
       AND dr.status='UNKNOWN'
       AND dr.channel='EMAIL'
       AND lower(coalesce(dr.provider,''))='mailersend'
       AND dr.provider_claimed_at IS NULL
  ) THEN
    RAISE EXCEPTION 'ASSERT_RESERVATION_FIXTURE_REQUEST_NOT_ELIGIBLE';
  END IF;

  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(
      '00000000-0000-0000-0000-000000000001'
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'ASSERT_RESERVATION_FIXTURE_ENTITLEMENT_FAILED: %',SQLERRM;
  END;

  v_ok := henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000005'
  );
  IF v_ok IS NOT TRUE THEN
    RAISE EXCEPTION 'ASSERT_FIRST_USAGE_RESERVATION_DENIED';
  END IF;
END;
$reserve_initial$;

SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000005',
  'mailersend',NULL,400,'FAILED','provider_rejected',false,'{}'::jsonb
);

DO $reserve_retry$
DECLARE v_state text;
BEGIN
  SELECT state INTO v_state FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000005';
  IF v_state <> 'RELEASED' THEN
    RAISE EXCEPTION 'ASSERT_FAILED_ATTEMPT_DID_NOT_RELEASE_USAGE_SLOT';
  END IF;
  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000005'
  ) IS NOT TRUE THEN
    RAISE EXCEPTION 'ASSERT_RETRY_RESERVATION_DENIED';
  END IF;
END;
$reserve_retry$;

INSERT INTO usage_test_attempt
SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000005',
  'mailersend','fixture-accepted-2',202,'ACCEPTED',NULL,false,'{}'::jsonb
);
-- The production-shaped AFTER INSERT trigger records the accepted attempt once.

SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000005',
  'mailersend','fixture-failed-after-accept',400,'FAILED','later_status',false,'{}'::jsonb
);

DO $reservation_consumed$
DECLARE v_state text;
BEGIN
  SELECT state INTO v_state FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000005';
  IF v_state <> 'CONSUMED' THEN
    RAISE EXCEPTION 'ASSERT_BILLABLE_PRIOR_ATTEMPT_RESERVATION_RELEASED';
  END IF;
  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000005'
  ) IS NOT FALSE THEN
    RAISE EXCEPTION 'ASSERT_CONSUMED_REQUEST_RESERVED_AGAIN';
  END IF;
END;
$reservation_consumed$;

-- A MailerSend bounce is a post-handoff event, not proof that no email was
-- accepted. Even when the initial ACCEPTED result/usage measurement was lost,
-- the provider message ID and event classification must keep the slot consumed.
INSERT INTO henvalt.delivery_requests(
  id,tenant_id,recipient_reference,status,channel,provider,provider_claimed_at
) VALUES
  ('00000000-0000-0000-0000-000000000008','00000000-0000-0000-0000-000000000001','hard-bounce@example.test','UNKNOWN','EMAIL','mailersend',NULL),
  ('00000000-0000-0000-0000-000000000009','00000000-0000-0000-0000-000000000001','soft-bounce@example.test','UNKNOWN','EMAIL','mailersend',NULL);

DO $bounce_reservations$
DECLARE
  v_state text;
BEGIN
  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000008'
  ) IS NOT TRUE THEN
    RAISE EXCEPTION 'ASSERT_HARD_BOUNCE_INITIAL_RESERVATION_FAILED';
  END IF;
  UPDATE henvalt.delivery_requests SET provider_claimed_at=now()
   WHERE id='00000000-0000-0000-0000-000000000008';
  PERFORM henvalt.record_delivery_result(
    '00000000-0000-0000-0000-000000000008',
    'mailersend','hard-bounce-provider-message',550,'FAILED',
    'ACTIVITY_HARD_BOUNCED',false,'{}'::jsonb
  );
  SELECT state INTO v_state FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000008';
  IF v_state <> 'CONSUMED' THEN
    RAISE EXCEPTION 'ASSERT_HARD_BOUNCE_RELEASED_RESERVED_SLOT';
  END IF;
  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000008'
  ) IS NOT FALSE THEN
    RAISE EXCEPTION 'ASSERT_HARD_BOUNCE_SLOT_REUSED';
  END IF;

  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000009'
  ) IS NOT TRUE THEN
    RAISE EXCEPTION 'ASSERT_SOFT_BOUNCE_INITIAL_RESERVATION_FAILED';
  END IF;
  UPDATE henvalt.delivery_requests SET provider_claimed_at=now()
   WHERE id='00000000-0000-0000-0000-000000000009';
  PERFORM henvalt.record_delivery_result(
    '00000000-0000-0000-0000-000000000009',
    'mailersend','soft-bounce-provider-message',450,'FAILED',
    'ACTIVITY_SOFT_BOUNCED',false,'{}'::jsonb
  );
  SELECT state INTO v_state FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000009';
  IF v_state <> 'CONSUMED' THEN
    RAISE EXCEPTION 'ASSERT_SOFT_BOUNCE_RELEASED_RESERVED_SLOT';
  END IF;
  IF henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000009'
  ) IS NOT FALSE THEN
    RAISE EXCEPTION 'ASSERT_SOFT_BOUNCE_SLOT_REUSED';
  END IF;
END;
$bounce_reservations$;

-- A provider delivery status is not a second outbound send for the same request.
INSERT INTO henvalt.delivery_requests(
  id,tenant_id,recipient_reference,status,channel,provider,provider_claimed_at
) VALUES
  ('00000000-0000-0000-0000-000000000006','00000000-0000-0000-0000-000000000001','status-update@example.test','UNKNOWN','EMAIL','mailersend',NULL),
  ('00000000-0000-0000-0000-000000000007','00000000-0000-0000-0000-000000000001','failed-then-accepted@example.test','UNKNOWN','EMAIL','mailersend',NULL);

SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000006','mailersend','status-accepted',202,'ACCEPTED',NULL,false,'{}'::jsonb
);
SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000006','mailersend','status-delivered',200,'DELIVERED',NULL,false,'{}'::jsonb
);
SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000007','mailersend','retry-failed',400,'FAILED','provider_rejected',false,'{}'::jsonb
);
SELECT henvalt.record_delivery_result(
  '00000000-0000-0000-0000-000000000007','mailersend','retry-accepted',202,'ACCEPTED',NULL,false,'{}'::jsonb
);

DO $per_request_usage_dedupe$
DECLARE v_status_update_units integer; v_retry_units integer;
BEGIN
  SELECT count(*) INTO v_status_update_units
    FROM henvalt.email_usage_measurements eum
    JOIN henvalt.delivery_attempts da ON da.id=eum.delivery_attempt_id
   WHERE da.delivery_request_id='00000000-0000-0000-0000-000000000006';
  SELECT count(*) INTO v_retry_units
    FROM henvalt.email_usage_measurements eum
    JOIN henvalt.delivery_attempts da ON da.id=eum.delivery_attempt_id
   WHERE da.delivery_request_id='00000000-0000-0000-0000-000000000007';
  IF v_status_update_units<>1 THEN
    RAISE EXCEPTION 'ASSERT_ACCEPTED_DELIVERED_COUNTS_ONE_BILLABLE_EMAIL: %',v_status_update_units;
  END IF;
  IF v_retry_units<>1 THEN
    RAISE EXCEPTION 'ASSERT_FAILED_THEN_ACCEPTED_COUNTS_ONE_BILLABLE_EMAIL: %',v_retry_units;
  END IF;
END;
$per_request_usage_dedupe$;

DELETE FROM henvalt.email_usage_measurements eum
USING henvalt.delivery_attempts da
WHERE da.id=eum.delivery_attempt_id
  AND da.delivery_request_id IN (
    '00000000-0000-0000-0000-000000000006',
    '00000000-0000-0000-0000-000000000007'
  );
DELETE FROM henvalt.delivery_attempts
WHERE delivery_request_id IN (
  '00000000-0000-0000-0000-000000000006',
  '00000000-0000-0000-0000-000000000007'
);
DELETE FROM henvalt.delivery_requests
WHERE id IN (
  '00000000-0000-0000-0000-000000000006',
  '00000000-0000-0000-0000-000000000007'
);




DO $attempt_write_boundary$
BEGIN
  IF has_table_privilege('service_role','henvalt.delivery_attempts','INSERT')
     OR has_table_privilege('service_role','henvalt.delivery_attempts','UPDATE')
     OR has_table_privilege('service_role','henvalt.delivery_attempts','DELETE')
     OR has_table_privilege('authenticated','henvalt.delivery_attempts','INSERT')
     OR has_table_privilege('anon','henvalt.delivery_attempts','INSERT') THEN
    RAISE EXCEPTION 'ASSERT_DELIVERY_ATTEMPT_DIRECT_DML_NOT_REVOKED';
  END IF;
  IF NOT has_function_privilege(
    'service_role',
    'henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'ASSERT_DELIVERY_RESULT_RPC_NOT_EXECUTABLE';
  END IF;
END;
$attempt_write_boundary$;
