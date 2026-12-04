\set ON_ERROR_STOP on
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE SCHEMA henvalt;
CREATE TYPE henvalt.channel_type AS ENUM('EMAIL','SMS');
CREATE TYPE henvalt.delivery_mode AS ENUM('HENVALT_MANAGED','MERCHANT_MANAGED');
CREATE TYPE henvalt.delivery_state AS ENUM('PENDING','UNKNOWN','DELIVERED','FAILED','REJECTED');
CREATE TYPE henvalt.intervention_status AS ENUM('PENDING','SCHEDULED','READY','SENDING','SENT','DELIVERED','SKIPPED','FAILED','CANCELLED');
CREATE TYPE henvalt.opportunity_status AS ENUM('DETECTED','ELIGIBLE','INELIGIBLE','CLOSED','SUPPRESSED','EXPIRED','RECOVERED');
CREATE TYPE henvalt.tenant_status AS ENUM('ACTIVE','SUSPENDED');
CREATE TABLE henvalt.tenants(id uuid primary key,status henvalt.tenant_status,settings jsonb default '{}',updated_at timestamptz default now());
CREATE TABLE henvalt.shopify_connections(id uuid primary key,tenant_id uuid,shop_domain text,active boolean default true);
CREATE TABLE henvalt.opportunities(id uuid primary key,tenant_id uuid,shopify_connection_id uuid,status henvalt.opportunity_status,expires_at timestamptz,customer_id uuid,opportunity_type text,metadata jsonb default '{}');
CREATE TABLE henvalt.recovery_sequences(id uuid primary key,tenant_id uuid,opportunity_id uuid,status text);
CREATE TABLE henvalt.recovery_interventions(id uuid primary key,tenant_id uuid,sequence_id uuid,opportunity_id uuid,shopify_connection_id uuid,status henvalt.intervention_status,sent_at timestamptz,delivered_at timestamptz,channel henvalt.channel_type,step_number integer,template_reference text,recipient_reference text,idempotency_key text,correlation_id uuid,scheduled_at timestamptz,cancelled_at timestamptz,updated_at timestamptz default now());
CREATE TABLE henvalt.delivery_requests(id uuid primary key,tenant_id uuid,intervention_id uuid,recovery_id uuid,opportunity_id uuid,channel text,delivery_mode henvalt.delivery_mode,recipient_reference text,message_reference uuid,template_reference text,tracking_token text,scheduled_at timestamptz,status henvalt.delivery_state,provider text,provider_message_id text,idempotency_key text,correlation_id uuid,provider_claimed_at timestamptz,created_at timestamptz default now(),updated_at timestamptz default now());
CREATE TABLE henvalt.messages(id uuid primary key,tenant_id uuid,intervention_id uuid,recipient text,subject text,body text,metadata jsonb default '{}');
CREATE TABLE henvalt.customers(id uuid primary key,tenant_id uuid,email text,shopify_customer_id text,email_consent boolean);
CREATE TABLE henvalt.email_suppressions(id uuid,tenant_id uuid,customer_id uuid,email_normalized text,active boolean,source text,reason text,cleared_at timestamptz);
CREATE TABLE henvalt.audit_log(tenant_id uuid,event_name text,entity_type text,entity_id uuid,actor_type text,actor_reference text,payload jsonb,correlation_id uuid);
CREATE TABLE henvalt.shopify_sender_profiles(id uuid,tenant_id uuid,shopify_connection_id uuid,profile jsonb,complete boolean,postal_address_present boolean,confirmed_at timestamptz,updated_at timestamptz);
CREATE TABLE henvalt.orders(id uuid,tenant_id uuid,checkout_id uuid,tracking_token text,financial_status text,cancelled_at timestamptz,ordered_at timestamptz,currency char(3));
CREATE TABLE henvalt.order_attributions(id uuid,tenant_id uuid,order_id uuid,recovery_id uuid,opportunity_id uuid,attribution_confidence text,attributed_value numeric);
CREATE TABLE henvalt.revenue_ledger(id uuid,tenant_id uuid,order_id uuid,recovery_id uuid,opportunity_id uuid,attribution_id uuid,entry_type text,amount numeric,currency char(3),attribution_confidence text,billable boolean,billing_status text,metadata jsonb);
CREATE TABLE henvalt.checkouts(id uuid,tenant_id uuid,customer_id uuid,metadata jsonb,updated_at timestamptz);
CREATE TABLE henvalt.sending_identities(id uuid,tenant_id uuid,channel text,delivery_mode text,provider text,sender_reference text,provider_config_id uuid,active boolean,updated_at timestamptz,created_at timestamptz);
CREATE TABLE henvalt.provider_configs(id uuid,tenant_id uuid,channel text,provider text,credentials_secret_ref text,configuration jsonb,active boolean);
CREATE TABLE henvalt.country_code_registry(country_code text,enabled boolean);
CREATE TABLE henvalt.background_jobs(id uuid,tenant_id uuid,job_type text,payload jsonb,priority int,attempts int,max_attempts int,run_at timestamptz,correlation_id uuid,idempotency_key text,status text);
CREATE OR REPLACE FUNCTION henvalt.evaluate_eligibility(uuid) RETURNS henvalt.opportunity_status LANGUAGE sql AS $$ SELECT 'ELIGIBLE'::henvalt.opportunity_status $$;
CREATE OR REPLACE FUNCTION henvalt.apply_eligibility(uuid,henvalt.opportunity_status) RETURNS void LANGUAGE sql AS $$ SELECT NULL::void $$;
CREATE OR REPLACE FUNCTION henvalt.create_intervention_and_enqueue(uuid,henvalt.channel_type,int,timestamptz,text,text,text,uuid) RETURNS uuid LANGUAGE sql AS $$ SELECT gen_random_uuid() $$;

CREATE FUNCTION henvalt.create_intervention(p_recovery_id uuid,p_channel henvalt.channel_type,p_step_number integer,p_scheduled_at timestamptz,p_template_reference text,p_recipient_reference text,p_idempotency_key text,p_correlation_id uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_recovery henvalt.recovery_sequences%ROWTYPE; v_opportunity henvalt.opportunities%ROWTYPE; v_intervention henvalt.recovery_interventions%ROWTYPE; v_intervention_id uuid; v_correlation uuid; v_job_type text:='execute_intervention'; v_job_payload jsonb; v_reactivated boolean:=false;
BEGIN
  SELECT * INTO v_recovery
  FROM henvalt.recovery_sequences
  WHERE id=p_recovery_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Recovery sequence not found: %',p_recovery_id; END IF;
  RETURN gen_random_uuid();
END;
$function$;

CREATE FUNCTION henvalt.create_delivery_request(p_intervention_id uuid,p_message_id uuid,p_recipient_reference text,p_delivery_mode henvalt.delivery_mode,p_provider text,p_template_reference text,p_tracking_token text,p_scheduled_at timestamptz,p_idempotency_key text,p_correlation_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_tenant_id uuid; v_recovery_id uuid; v_opportunity_id uuid; v_channel text; v_existing henvalt.delivery_requests%ROWTYPE; v_delivery_id uuid;
BEGIN
  SELECT tenant_id, sequence_id, opportunity_id, channel
    INTO v_tenant_id, v_recovery_id, v_opportunity_id, v_channel
    FROM henvalt.recovery_interventions
   WHERE id = p_intervention_id
   FOR UPDATE;
  RETURN gen_random_uuid();
END;
$function$;

CREATE FUNCTION henvalt.authorize_delivery_request(p_tenant_id uuid,p_delivery_request_id uuid,p_intervention_id uuid,p_recovery_id uuid,p_opportunity_id uuid,p_recipient text,p_idempotency_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_tenant_status henvalt.tenant_status; v_request henvalt.delivery_requests%ROWTYPE;
BEGIN
  SELECT status INTO v_tenant_status FROM henvalt.tenants WHERE id = p_tenant_id;
  RETURN jsonb_build_object('can_send',false);
END;
$function$;

CREATE FUNCTION henvalt.record_delivery_result(p_delivery_request_id uuid,p_provider text,p_provider_message_id text,p_provider_status_code integer,p_state henvalt.delivery_state,p_error_class text,p_retryable boolean,p_provider_response jsonb)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_tenant_id uuid; v_intervention_id uuid; v_current_state henvalt.delivery_state;
BEGIN
  SELECT tenant_id, intervention_id INTO v_tenant_id, v_intervention_id
  FROM henvalt.delivery_requests WHERE id=p_delivery_request_id;
  PERFORM 1 FROM henvalt.recovery_interventions WHERE id = v_intervention_id AND tenant_id = v_tenant_id FOR UPDATE;
  RETURN p_delivery_request_id;
END;
$function$;

CREATE FUNCTION henvalt.suppress_customer_recovery(p_tenant_id uuid,p_customer_id uuid,p_reason text DEFAULT 'email_consent_revoked')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE
  v_suppressed_opportunities integer:=0;
  v_cancelled_sequences integer:=0;
  v_cancelled_interventions integer:=0;
  v_rejected_deliveries integer := 0;
BEGIN
  IF p_tenant_id IS NULL OR p_customer_id IS NULL THEN
    RAISE EXCEPTION 'TENANT_AND_CUSTOMER_REQUIRED' USING ERRCODE = '22023';
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE FUNCTION henvalt.stop_recovery_after_order(p_attribution_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_recovery_id uuid; v_order_id uuid; v_tenant_id uuid; v_checkout_id uuid; v_tracking_token text; v_confidence text; v_financial_status text; v_cancelled_at timestamptz; v_ordered_at timestamptz; v_should_mark_recovered boolean:=false;
BEGIN
  IF v_recovery_id IS NULL THEN
    RETURN false;
  END IF;
  RETURN true;
END;
$function$;

CREATE FUNCTION henvalt.claim_intervention_for_send(p_intervention_id uuid)
RETURNS TABLE(intervention_id uuid,claim_state text) LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_status henvalt.intervention_status;
BEGIN

  SELECT status INTO v_status
  FROM henvalt.recovery_interventions
  WHERE id=p_intervention_id
  FOR UPDATE;
  RETURN;
END;
$function$;

CREATE FUNCTION henvalt.resolve_intervention_send_failure(p_intervention_id uuid,p_final_status henvalt.intervention_status,p_reason text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_intervention henvalt.recovery_interventions%ROWTYPE;
BEGIN
  IF p_final_status NOT IN ('READY','SKIPPED','FAILED') THEN
    RAISE EXCEPTION 'Unsupported failure resolution status: %',p_final_status;
  END IF;
  SELECT * INTO v_intervention FROM henvalt.recovery_interventions WHERE id=p_intervention_id FOR UPDATE;
  RETURN true;
END;
$function$;

CREATE FUNCTION henvalt.get_mailersend_token_for_delivery(p_tenant_id uuid,p_delivery_request_id uuid)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','henvalt','vault','pg_temp' AS $function$
DECLARE v_secret_ref text; v_token text; v_claimed_id uuid; v_verified_domain text; v_sender_domain text;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_IDENTITY_REQUIRED' USING ERRCODE = '22023';
  END IF;
  UPDATE henvalt.delivery_requests dr SET provider_claimed_at=now() WHERE dr.id=p_delivery_request_id;
  RETURN 'test';
END;
$function$;

CREATE FUNCTION henvalt.schedule_next_recovery_intervention(p_delivery_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','henvalt','pg_temp' AS $function$
DECLARE v_delivery henvalt.delivery_requests%ROWTYPE; v_intervention henvalt.recovery_interventions%ROWTYPE; v_sequence henvalt.recovery_sequences%ROWTYPE; v_opportunity henvalt.opportunities%ROWTYPE; v_customer henvalt.customers%ROWTYPE; v_checkout henvalt.checkouts%ROWTYPE; v_next_step integer;
BEGIN
  if not found or v_opportunity.status <> 'ELIGIBLE' then
    return jsonb_build_object('scheduled', false, 'reason', 'opportunity_not_open');
  end if;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE FUNCTION henvalt.post_recovery_to_ledger(p_attribution_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_tenant_id uuid; v_order_id uuid; v_recovery_id uuid; v_opportunity_id uuid; v_confidence text; v_amount numeric; v_currency char(3); v_financial_status text; v_cancelled_at timestamptz; v_existing uuid; v_ledger_id uuid;
BEGIN
  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Attribution not found';
  END IF;
  RETURN NULL;
END;
$function$;

CREATE FUNCTION henvalt.recover_stale_interventions(p_stale_after_seconds integer DEFAULT 900)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE
  v_count integer;
BEGIN
  IF p_stale_after_seconds < 60 THEN
    RAISE EXCEPTION 'Stale threshold must be at least 60 seconds';
  END IF;
  UPDATE henvalt.recovery_interventions ri
     SET status = 'READY',
         updated_at = now()
   WHERE ri.status = 'SENDING'
     AND ri.updated_at < now() - make_interval(secs => p_stale_after_seconds)
     AND NOT EXISTS (
       SELECT 1 FROM henvalt.delivery_requests dr
       WHERE dr.tenant_id = ri.tenant_id AND dr.intervention_id = ri.id AND dr.status <> 'PENDING'
     );
  RETURN 0;
END;
$function$;

CREATE FUNCTION henvalt.apply_shopify_email_consent_update(p_tenant_id uuid,p_shopify_customer_id text,p_email text,p_email_consent boolean,p_metadata jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','henvalt','pg_temp' AS $function$
DECLARE
  v_customer_id uuid;
  v_previous_consent boolean;
  v_suppressed_opportunities integer:=0;
  v_cancelled_sequences integer:=0;
  v_cancelled_interventions integer:=0;
  v_rejected_deliveries integer := 0;
BEGIN
  IF p_email_consent IS FALSE THEN
    IF lower(coalesce(p_metadata->>'consent_state',''))='unsubscribed' THEN
      NULL;
    END IF;
  END IF;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE FUNCTION henvalt.control_plane_update_sender_profile(p_shop_domain text,p_profile jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE v_tenant henvalt.tenants%ROWTYPE; v_connection_id uuid; v_profile jsonb; v_name text; v_address1 text; v_city text; v_country text; v_country_name text; v_postal text; v_email text; v_confirmed boolean; v_postal_present boolean; v_opportunity henvalt.opportunities%ROWTYPE; v_intervention henvalt.recovery_interventions%ROWTYPE; v_eligibility henvalt.opportunity_status; v_recipient text; v_reactivated_count integer:=0;
BEGIN
  FOR v_opportunity IN
    SELECT op.* FROM henvalt.opportunities op
    WHERE op.tenant_id=v_tenant.id
    FOR UPDATE
  LOOP
    v_eligibility := henvalt.evaluate_eligibility(v_opportunity.id);
  END LOOP;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE FUNCTION henvalt.apply_eligibility(p_opportunity_id uuid,p_status henvalt.opportunity_status)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','henvalt','pg_temp' AS $function$
DECLARE v_updated integer;
BEGIN
  IF p_status NOT IN ('ELIGIBLE','INELIGIBLE','SUPPRESSED','EXPIRED') THEN RAISE EXCEPTION 'Invalid status'; END IF;
  UPDATE henvalt.opportunities SET status=p_status WHERE id=p_opportunity_id;
  RETURN true;
END;
$function$;

CREATE FUNCTION henvalt.create_recovery_sequence(p_opportunity_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','public' AS $function$
DECLARE v_opportunity henvalt.opportunities%ROWTYPE; v_recovery_id uuid;
BEGIN
  SELECT *
    INTO v_opportunity
    FROM henvalt.opportunities
   WHERE id = p_opportunity_id
   FOR UPDATE;
  RETURN gen_random_uuid();
END;
$function$;

CREATE FUNCTION henvalt.prepare_one_off_test_delivery(p_opportunity_id uuid,p_recipient text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','public','extensions','pg_temp' AS $function$
DECLARE v_tenant_id constant uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; v_opportunity henvalt.opportunities%ROWTYPE; v_op henvalt.opportunities%ROWTYPE;
BEGIN
  IF p_opportunity_id IS DISTINCT FROM 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'::uuid THEN
    RETURN jsonb_build_object('can_send',false);
  END IF;
  SELECT * INTO v_op
  FROM henvalt.opportunities
  WHERE id=p_opportunity_id AND tenant_id=v_tenant_id
  FOR UPDATE;
  RETURN '{}'::jsonb;
END;
$function$;

CREATE FUNCTION henvalt.reauthorize_one_off_test_delivery(p_delivery_request_id uuid,p_recipient text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','public','pg_temp' AS $function$
DECLARE v_tenant_id constant uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'; v_opportunity_id constant uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'; v_request henvalt.delivery_requests%ROWTYPE;
BEGIN
  IF p_delivery_request_id IS NULL THEN RETURN jsonb_build_object('can_send',false); END IF;
  SELECT * INTO v_request
  FROM henvalt.delivery_requests
  WHERE id=p_delivery_request_id AND tenant_id=v_tenant_id
  FOR UPDATE;
  RETURN '{}'::jsonb;
END;
$function$;
