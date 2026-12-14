-- Combined fixture: extend the signed-order and commercial fixture with
-- the actual recovery evaluator and guarded provider envelope catalog snapshots.
-- Customer identity, checkout projection and queued message creation are fixture
-- seams, not substitutes for untracked production RPC definitions.
ALTER TABLE henvalt.canonical_events ALTER COLUMN currency TYPE character(3);
ALTER TABLE henvalt.customers ADD COLUMN IF NOT EXISTS metadata jsonb NOT NULL DEFAULT '{}';
ALTER TABLE henvalt.opportunities ALTER COLUMN status TYPE henvalt.opportunity_status USING status::henvalt.opportunity_status;
ALTER TABLE henvalt.recovery_sequences ALTER COLUMN id SET DEFAULT gen_random_uuid(),ADD COLUMN IF NOT EXISTS started_at timestamptz;
CREATE UNIQUE INDEX fixture_one_sequence_per_opportunity ON henvalt.recovery_sequences(tenant_id,opportunity_id);
ALTER TABLE henvalt.recovery_interventions ADD COLUMN IF NOT EXISTS delivery_frozen_at timestamptz;
ALTER TABLE henvalt.delivery_requests ADD COLUMN IF NOT EXISTS provider_egress_started_at timestamptz, ADD COLUMN IF NOT EXISTS generation_number integer DEFAULT 1;
ALTER TABLE henvalt.provider_configs ADD COLUMN IF NOT EXISTS credentials_secret_ref text;
CREATE TABLE henvalt.country_code_registry(country_code text PRIMARY KEY,enabled boolean);
CREATE TABLE henvalt.communication_jurisdiction_policies(country_code text PRIMARY KEY,policy_profile text,policy_version text,enabled boolean);
CREATE TABLE henvalt.provider_send_control(control_key text PRIMARY KEY,provider_sending_enabled boolean);
CREATE TABLE henvalt.email_usage_measurements(tenant_id uuid,created_at timestamptz);
CREATE TABLE henvalt.email_usage_reservations(tenant_id uuid,delivery_request_id uuid,status text);
CREATE TABLE henvalt.delivery_retry_jobs(tenant_id uuid,intervention_id uuid,delivery_request_id uuid,job_id uuid);
CREATE TABLE vault.secrets(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),secret text NOT NULL,name text UNIQUE,description text);
-- Reuse the existing OAuth test adapter for Vault and the pre-existing
-- control_plane_connect_shop catalog-shaped fixture. The actual finalizer
-- is loaded from its migration, not stubbed.
ALTER TABLE henvalt.tenants ALTER COLUMN id SET DEFAULT gen_random_uuid(),ADD COLUMN name text;
ALTER TABLE henvalt.shopify_connections ALTER COLUMN id SET DEFAULT gen_random_uuid(),
 ADD COLUMN IF NOT EXISTS shopify_shop_id text,ADD COLUMN IF NOT EXISTS access_token_secret_ref text,
 ADD COLUMN IF NOT EXISTS refresh_token_secret_ref text,ADD COLUMN IF NOT EXISTS access_token_expires_at timestamptz,
 ADD COLUMN IF NOT EXISTS refresh_token_expires_at timestamptz,ADD COLUMN IF NOT EXISTS token_type text,
 ADD COLUMN IF NOT EXISTS token_updated_at timestamptz,ADD COLUMN IF NOT EXISTS scopes text[] NOT NULL DEFAULT '{}',
 ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
CREATE UNIQUE INDEX fixture_oauth_shop_domain ON henvalt.shopify_connections(lower(shop_domain));
CREATE TABLE henvalt.shopify_oauth_states(state_hash text PRIMARY KEY,shop_domain text NOT NULL,expires_at timestamptz NOT NULL,consumed_at timestamptz,initiated_by_user_id uuid NOT NULL);
create function vault.create_secret(p_secret text,p_name text,p_description text,p_key_id uuid)
returns uuid language plpgsql security definer set search_path=pg_catalog,vault as $$
declare v_id uuid;
begin
  insert into vault.secrets(name,secret,description)
  values(p_name,p_secret,p_description)
  on conflict(name) do update set secret=excluded.secret,description=excluded.description
  returning id into v_id;
  return v_id;
end $$;
create function vault.update_secret(p_id uuid,p_secret text,p_name text,p_description text,p_key_id uuid)
returns void language sql security definer set search_path=pg_catalog,vault as $$
  update vault.secrets set secret=p_secret,name=p_name,description=p_description where id=p_id
$$;


create function henvalt.control_plane_connect_shop(p_shop_domain text)
returns jsonb language plpgsql security definer set search_path=henvalt,pg_temp as $$
declare
  v_shop text := lower(btrim(coalesce(p_shop_domain,'')));
  v_tenant_id uuid;
  v_connection_id uuid;
  v_status text;
  v_was_active boolean := false;
  v_created boolean := false;
begin
  if v_shop !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$' then
    raise exception 'Invalid Shopify shop domain' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v_shop,0));
  select sc.tenant_id,sc.id,sc.active,t.status
    into v_tenant_id,v_connection_id,v_was_active,v_status
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id=sc.tenant_id
   where lower(sc.shop_domain)=v_shop
   limit 1 for update of sc,t;
  if v_connection_id is null then
    insert into henvalt.tenants(name,status,settings)
    values(v_shop,'ACTIVE',jsonb_build_object('provisioned_by','shopify_control_plane'))
    returning id into v_tenant_id;
    insert into henvalt.shopify_connections(tenant_id,shop_domain,scopes,active)
    values(v_tenant_id,v_shop,array['read_orders']::text[],true)
    returning id into v_connection_id;
    v_created:=true;
  else
    if v_status in ('SUSPENDED','DISABLED') then
      raise exception 'HENVALT tenant is not active' using errcode='42501';
    end if;
    update henvalt.shopify_connections set active=true,updated_at=now() where id=v_connection_id;
  end if;
  if v_created or not v_was_active then
    insert into henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload)
    values(v_tenant_id,'shopify_app_connected','shopify_connection',v_connection_id,
      'control_plane',v_shop,jsonb_build_object('shop_domain',v_shop));
  end if;
  return jsonb_build_object('linked',true,'shop_domain',v_shop,'tenant_id',v_tenant_id,'connection_id',v_connection_id);
end $$;


CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT current_setting('request.jwt.claim.role',true) $$;
INSERT INTO henvalt.country_code_registry VALUES('NZ',true);
INSERT INTO henvalt.provider_send_control VALUES('global',true);

CREATE FUNCTION fixture.prepare_lifecycle(p_n integer,p_store text,p_amount numeric,p_rate numeric)
RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE t uuid; c uuid; actor uuid:=fixture.id(p_n+20); oauth jsonb;
 customer uuid:=fixture.id(p_n+30); checkout uuid:=fixture.id(p_n+40);
 op uuid:=fixture.id(p_n+50); ri uuid:=fixture.id(p_n+60); msg uuid:=fixture.id(p_n+70); dr uuid:=fixture.id(p_n+80);
 secret_id uuid:=fixture.id(p_n+90); pc uuid:=fixture.id(p_n+100); si uuid:=fixture.id(p_n+110);
 event uuid; duplicate_event uuid; seq uuid; offer uuid; receipt record; p jsonb; raw text; sig text;
 shop text:='fixture-'||p_store||'.myshopify.com'; email text:=p_store||'@example.invalid';
BEGIN
 INSERT INTO henvalt.shopify_oauth_states(state_hash,shop_domain,expires_at,initiated_by_user_id) VALUES
 (p_store||'-oauth',shop,clock_timestamp()+interval '10 minutes',actor),
 (p_store||'-expired',shop,clock_timestamp()-interval '1 minute',actor);
 BEGIN
  PERFORM henvalt.control_plane_finalize_shopify_oauth_install_expiring_for_owner(p_store||'-oauth',shop,'fixture-access-token-1234567890','fixture-refresh-token-1234567890',3600,86400,p_store,array['read_orders'],fixture.id(999));
  RAISE EXCEPTION 'foreign actor accepted OAuth state';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM henvalt.control_plane_finalize_shopify_oauth_install_expiring_for_owner(p_store||'-expired',shop,'fixture-access-token-1234567890','fixture-refresh-token-1234567890',3600,86400,p_store,array['read_orders'],actor);
  RAISE EXCEPTION 'expired OAuth state accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 oauth:=henvalt.control_plane_finalize_shopify_oauth_install_expiring_for_owner(p_store||'-oauth',shop,'fixture-access-token-1234567890','fixture-refresh-token-1234567890',3600,86400,p_store,array['read_orders'],actor);
 t:=(oauth->>'tenant_id')::uuid;c:=(oauth->>'connection_id')::uuid;
 IF oauth->>'installed'<>'true' OR NOT EXISTS(SELECT 1 FROM henvalt.tenant_memberships WHERE tenant_id=t AND user_id=actor AND role='OWNER')
 OR NOT EXISTS(SELECT 1 FROM henvalt.shopify_connections sc JOIN vault.secrets v ON v.id=sc.access_token_secret_ref::uuid WHERE sc.id=c AND sc.tenant_id=t AND sc.active AND v.secret='fixture-access-token-1234567890') THEN RAISE EXCEPTION 'OAuth did not persist exact owner and connection'; END IF;
 IF oauth ? 'access_token' OR oauth ? 'refresh_token' THEN RAISE EXCEPTION 'OAuth response exposed credential'; END IF;
 BEGIN
  PERFORM henvalt.control_plane_finalize_shopify_oauth_install_expiring_for_owner(p_store||'-oauth',shop,'fixture-replay-access-1234567890','fixture-replay-refresh-1234567890',3600,86400,p_store,array['read_orders'],actor);
  RAISE EXCEPTION 'consumed OAuth state accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 INSERT INTO henvalt.shopify_oauth_states(state_hash,shop_domain,expires_at,initiated_by_user_id) VALUES
 (p_store||'-other-shop','other-'||p_store||'.myshopify.com',clock_timestamp()+interval '10 minutes',actor);
 BEGIN
  PERFORM henvalt.control_plane_finalize_shopify_oauth_install_expiring_for_owner(p_store||'-other-shop','other-'||p_store||'.myshopify.com','fixture-other-access-1234567890','fixture-other-refresh-1234567890',3600,86400,p_store,array['read_orders'],actor);
  RAISE EXCEPTION 'actor created ambiguous second workspace';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 IF (SELECT count(*) FROM henvalt.tenant_memberships WHERE user_id=actor)<>1 THEN RAISE EXCEPTION 'ambiguous owner membership'; END IF;
 UPDATE henvalt.tenants SET settings='{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"enabled":true,"eventType":"abandoned_checkout"}]}}}' WHERE id=t;
 INSERT INTO henvalt.billing_accounts(tenant_id,provider,plan_key,recurring_amount,henvalt_percentage,usage_cap_amount,currency,provider_subscription_id,usage_line_item_id,status,test_mode,activated_at)
 VALUES(t,'SHOPIFY','STARTER',0,p_rate,1000,'USD','fixture-'||p_store||'-subscription','fixture-'||p_store||'-line','ACTIVE',false,clock_timestamp()-interval '1 day');
 offer:=henvalt.offer_performance_agreement(c,'fixture-lifecycle-v1','https://terms.example.invalid/fixture-lifecycle-v1',repeat('d',64));
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 IF henvalt.accept_performance_agreement(c,offer,'fixture-lifecycle-v1',repeat('d',64))#>>'{accepted,id}' IS DISTINCT FROM offer::text THEN RAISE EXCEPTION 'acceptance failed'; END IF;
 p:=jsonb_build_object('id',p_store||'-checkout','customer',jsonb_build_object('id',p_store||'-customer','email',email),'total_price',p_amount,'currency','USD','created_at',clock_timestamp()-interval '2 hours');
 raw:=encode(convert_to(p::text,'UTF8'),'base64'); sig:=encode(extensions.hmac(convert_to(p::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
 SELECT * INTO receipt FROM henvalt.receive_shopify_webhook_v1(shop,'checkouts/update',p_store||'-checkout-receipt',sig,raw,p,'{}');
 IF receipt.http_status<>200 THEN RAISE EXCEPTION 'checkout receipt rejected %',receipt.http_status; END IF;
 SELECT event_id INTO event FROM henvalt.upsert_canonical_event(t,receipt.webhook_id,'checkouts/update','RECOVERABLE','shopify',p_store||'-checkout-receipt',NULL,email,NULL,NULL,now(),p_amount,'USD',p,'{}','fixture:'||p_store||':checkout',NULL);
 SELECT event_id INTO duplicate_event FROM henvalt.upsert_canonical_event(t,receipt.webhook_id,'checkouts/update','RECOVERABLE','shopify',p_store||'-checkout-receipt',NULL,email,NULL,NULL,now(),p_amount,'USD',p,'{}','fixture:'||p_store||':checkout',NULL);
 IF event IS DISTINCT FROM duplicate_event OR NOT EXISTS(SELECT 1 FROM henvalt.canonical_events WHERE id=event AND tenant_id=t AND shopify_connection_id=c) THEN RAISE EXCEPTION 'checkout canonical scope or dedup failed'; END IF;
 -- Legacy identity and opportunity projection are not present as complete
 -- migration history. Explicitly model their output with the canonical FK.
 INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,shopify_customer_id,email,email_consent,metadata)
 VALUES(customer,t,c,p_store||'-customer',email,true,jsonb_build_object('country_code','NZ','email_marketing_consent_state','subscribed','email_consent_source','shopify_customer_marketing_consent','consent_updated_at',now()::text));
 INSERT INTO henvalt.checkouts(id,tenant_id,shopify_connection_id,customer_id,shopify_checkout_id,created_at,updated_at,metadata)
 VALUES(checkout,t,c,customer,p_store||'-checkout',now()-interval '2 hours',now()-interval '2 hours',jsonb_build_object('shop_domain',shop,'country_code','NZ'));
 INSERT INTO henvalt.opportunities(id,tenant_id,shopify_connection_id,customer_id,checkout_id,source_event_id,opportunity_type,status,value_at_risk,currency,created_at,expires_at,metadata)
 VALUES(op,t,c,customer,checkout,event,'ABANDONED_CHECKOUT','DETECTED',p_amount,'USD',now()-interval '2 hours',now()+interval '1 day',jsonb_build_object('shop_domain',shop));
 IF henvalt.evaluate_eligibility(op)<>'ELIGIBLE' THEN RAISE EXCEPTION 'eligibility failed'; END IF;
 UPDATE henvalt.opportunities SET status='ELIGIBLE' WHERE id=op;
 seq:=henvalt.create_recovery_sequence(op);
 IF seq IS NULL OR henvalt.create_recovery_sequence(op) IS DISTINCT FROM seq THEN RAISE EXCEPTION 'sequence dedup failed'; END IF;
 INSERT INTO henvalt.recovery_interventions(id,tenant_id,shopify_connection_id,opportunity_id,sequence_id,status) VALUES(ri,t,c,op,seq,'SENDING');
 INSERT INTO henvalt.messages(id,tenant_id,intervention_id,recipient,subject,body,metadata) VALUES(msg,t,ri,email,'Fixture recovery','<p>Fixture recovery</p>','{}');
 INSERT INTO henvalt.delivery_requests(id,tenant_id,shopify_connection_id,intervention_id,recovery_id,opportunity_id,message_reference,channel,delivery_mode,recipient_reference,status,provider,provider_claimed_at,generation_number)
 VALUES(dr,t,c,ri,seq,op,msg,'EMAIL','HENVALT_MANAGED',email,'UNKNOWN','mailersend',clock_timestamp(),1);
 INSERT INTO vault.secrets VALUES(secret_id,'synthetic-token-'||p_store||'-1234567890');
 INSERT INTO vault.decrypted_secrets VALUES(secret_id,'fixture-token-'||p_store,'synthetic-token-'||p_store||'-1234567890');
 INSERT INTO henvalt.provider_configs(id,tenant_id,channel,provider,credentials_secret_ref,configuration,active) VALUES(pc,t,'EMAIL','mailersend',secret_id::text,'{"credential_validated":"true","verified_domain":"example.invalid"}',true);
 INSERT INTO henvalt.sending_identities(id,tenant_id,channel,delivery_mode,provider,sender_reference,provider_config_id,active,metadata)
 VALUES(si,t,'EMAIL','HENVALT_MANAGED','mailersend','recovery@example.invalid',pc,true,'{"from_name":"Fixture sender"}');
 INSERT INTO henvalt.email_usage_reservations VALUES(t,dr,'RESERVED');
 RETURN jsonb_build_object('tenantId',t,'connectionId',c,'actor',actor,'customerId',customer,'opportunityId',op,'deliveryRequestId',dr,'interventionId',ri,'messageId',msg,'shop',shop,'store',p_store,'offerId',offer,'amount',p_amount,'rate',p_rate,'email',email);
END;
$fn$;