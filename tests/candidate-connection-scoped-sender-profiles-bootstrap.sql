\set ON_ERROR_STOP on
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE SCHEMA henvalt;
CREATE TYPE henvalt.opportunity_status AS ENUM ('DETECTED','ELIGIBLE','INELIGIBLE','CLOSED','SUPPRESSED');
CREATE TABLE henvalt.tenants(id uuid primary key,name text,status text,settings jsonb not null default '{}',updated_at timestamptz default now());
CREATE TABLE henvalt.shopify_connections(id uuid primary key,tenant_id uuid not null references henvalt.tenants(id),shop_domain text not null,active boolean not null default true);
CREATE TABLE henvalt.opportunities(id uuid primary key,tenant_id uuid not null,shopify_connection_id uuid,status henvalt.opportunity_status,expires_at timestamptz,customer_id uuid,opportunity_type text,metadata jsonb default '{}');
CREATE TABLE henvalt.recovery_sequences(id uuid primary key,tenant_id uuid not null,opportunity_id uuid,status text);
CREATE TABLE henvalt.recovery_interventions(id uuid primary key,tenant_id uuid not null,sequence_id uuid,opportunity_id uuid,shopify_connection_id uuid,status text,sent_at timestamptz,delivered_at timestamptz,channel text,step_number int,template_reference text,idempotency_key text,correlation_id uuid);
CREATE TABLE henvalt.messages(id uuid primary key,tenant_id uuid not null,intervention_id uuid not null,channel text not null,body text not null,metadata jsonb not null default '{}');
CREATE TABLE henvalt.delivery_requests(id uuid primary key,tenant_id uuid not null,intervention_id uuid not null,message_reference uuid,status text,provider_claimed_at timestamptz);
CREATE TABLE henvalt.customers(id uuid primary key,tenant_id uuid,email text);
CREATE TABLE henvalt.country_code_registry(country_code text primary key,enabled boolean);
CREATE TABLE henvalt.audit_log(tenant_id uuid,event_name text,entity_type text,entity_id uuid,actor_type text,actor_reference text,payload jsonb);
INSERT INTO henvalt.country_code_registry VALUES ('US',true),('GB',true),('PK',true);

CREATE OR REPLACE FUNCTION henvalt.evaluate_eligibility(uuid) RETURNS henvalt.opportunity_status
LANGUAGE sql AS $$ SELECT 'ELIGIBLE'::henvalt.opportunity_status $$;
CREATE OR REPLACE FUNCTION henvalt.apply_eligibility(uuid,henvalt.opportunity_status) RETURNS void
LANGUAGE sql AS $function$ SELECT NULL::void $function$;
CREATE OR REPLACE FUNCTION henvalt.create_intervention_and_enqueue(uuid,text,int,timestamptz,text,text,text,uuid) RETURNS uuid
LANGUAGE sql AS $$ SELECT gen_random_uuid() $$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_update_sender_profile(p_shop_domain text,p_profile jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'henvalt','pg_temp' AS $function$
DECLARE
  v_shop text := lower(trim(p_shop_domain));
  v_tenant henvalt.tenants%ROWTYPE;
  v_profile jsonb;
  v_postal_present boolean;
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_eligibility henvalt.opportunity_status;
  v_recipient text;
  v_reactivated_count integer := 0;
BEGIN
  SELECT t.* INTO v_tenant
  FROM henvalt.shopify_connections sc JOIN henvalt.tenants t ON t.id=sc.tenant_id
  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status='ACTIVE'
  FOR UPDATE OF t;
  IF NOT FOUND THEN RETURN jsonb_build_object('updated',false,'reason','active_shop_connection_not_found'); END IF;
  UPDATE henvalt.tenants
  SET settings=jsonb_set(COALESCE(settings,'{}'::jsonb),'{messaging_compliance}',
    COALESCE(settings->'messaging_compliance','{}'::jsonb)
      || jsonb_build_object('sender_profile',v_profile,'sender_profile_complete',true,'postal_address_present',v_postal_present),true),
    updated_at=now()
  WHERE id=v_tenant.id;

  UPDATE henvalt.messages m
  SET body=regexp_replace(m.body,'<div data-henvalt-sender-footer=\"v1\".*?</div>','','is')
  FROM henvalt.delivery_requests dr
  WHERE dr.tenant_id=v_tenant.id AND dr.message_reference=m.id AND m.tenant_id=dr.tenant_id
    AND dr.status='PENDING' AND dr.provider_claimed_at IS NULL;

  INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload)
  VALUES(v_tenant.id,'merchant_sender_profile_confirmed','tenant',v_tenant.id,'merchant',v_shop,
    jsonb_build_object('country_code','US','confirmed',true));

  FOR v_opportunity IN
    SELECT op.*
    FROM henvalt.opportunities op
    WHERE op.tenant_id=v_tenant.id
      AND op.status='INELIGIBLE'
      AND (op.expires_at IS NULL OR op.expires_at>now())
      AND EXISTS (
        SELECT 1 FROM henvalt.recovery_interventions ri
        JOIN henvalt.recovery_sequences rs ON rs.id=ri.sequence_id AND rs.tenant_id=ri.tenant_id
        WHERE ri.tenant_id=op.tenant_id
          AND ri.opportunity_id=op.id
          AND ri.status='SKIPPED'
          AND ri.sent_at IS NULL
          AND ri.delivered_at IS NULL
          AND rs.status IN ('SCHEDULED','ACTIVE')
          AND NOT EXISTS (SELECT 1 FROM henvalt.messages m WHERE m.tenant_id=ri.tenant_id AND m.intervention_id=ri.id)
          AND NOT EXISTS (SELECT 1 FROM henvalt.delivery_requests dr WHERE dr.tenant_id=ri.tenant_id AND dr.intervention_id=ri.id)
      )
    FOR UPDATE
  LOOP
    v_eligibility := henvalt.evaluate_eligibility(v_opportunity.id);
    PERFORM henvalt.apply_eligibility(v_opportunity.id, v_eligibility);
    IF v_eligibility='ELIGIBLE' THEN
      SELECT ri.* INTO v_intervention
      FROM henvalt.recovery_interventions ri
      JOIN henvalt.recovery_sequences rs ON rs.id=ri.sequence_id AND rs.tenant_id=ri.tenant_id
      WHERE ri.tenant_id=v_tenant.id
        AND ri.opportunity_id=v_opportunity.id
        AND ri.status='SKIPPED'
        AND ri.sent_at IS NULL
        AND ri.delivered_at IS NULL
        AND rs.status IN ('SCHEDULED','ACTIVE')
        AND NOT EXISTS (SELECT 1 FROM henvalt.messages m WHERE m.tenant_id=ri.tenant_id AND m.intervention_id=ri.id)
        AND NOT EXISTS (SELECT 1 FROM henvalt.delivery_requests dr WHERE dr.tenant_id=ri.tenant_id AND dr.intervention_id=ri.id)
      ORDER BY ri.step_number
      LIMIT 1
      FOR UPDATE OF ri;
      IF FOUND THEN
        SELECT c.email INTO v_recipient FROM henvalt.customers c
        WHERE c.id=v_opportunity.customer_id AND c.tenant_id=v_tenant.id;
        IF NULLIF(btrim(v_recipient),'') IS NOT NULL THEN
          PERFORM henvalt.create_intervention_and_enqueue(v_intervention.sequence_id,v_intervention.channel::text,
            v_intervention.step_number,now(),v_intervention.template_reference,v_recipient,
            v_intervention.idempotency_key,v_intervention.correlation_id);
          v_reactivated_count := v_reactivated_count + 1;
        END IF;
      END IF;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('updated',true);
END;
$function$;
