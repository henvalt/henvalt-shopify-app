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
CREATE TABLE vault.secrets(id uuid PRIMARY KEY,secret text NOT NULL);
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT current_setting('request.jwt.claim.role',true) $$;
INSERT INTO henvalt.country_code_registry VALUES('NZ',true);
INSERT INTO henvalt.provider_send_control VALUES('global',true);

CREATE FUNCTION fixture.prepare_lifecycle(p_n integer,p_store text,p_amount numeric,p_rate numeric)
RETURNS jsonb LANGUAGE plpgsql AS $fn$
DECLARE t uuid:=fixture.id(p_n); c uuid:=fixture.id(p_n+10); actor uuid:=fixture.id(p_n+20);
 customer uuid:=fixture.id(p_n+30); checkout uuid:=fixture.id(p_n+40);
 op uuid:=fixture.id(p_n+50); ri uuid:=fixture.id(p_n+60); msg uuid:=fixture.id(p_n+70); dr uuid:=fixture.id(p_n+80);
 secret_id uuid:=fixture.id(p_n+90); pc uuid:=fixture.id(p_n+100); si uuid:=fixture.id(p_n+110);
 event uuid; duplicate_event uuid; seq uuid; offer uuid; receipt record; p jsonb; raw text; sig text;
 shop text:='fixture-'||p_store||'.myshopify.com'; email text:=p_store||'@example.invalid';
BEGIN
 INSERT INTO henvalt.tenants(id,status,settings) VALUES(t,'ACTIVE','{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"enabled":true,"eventType":"abandoned_checkout"}]}}}');
 INSERT INTO henvalt.shopify_connections(id,tenant_id,active,shop_domain) VALUES(c,t,true,shop);
 INSERT INTO henvalt.tenant_memberships VALUES(t,actor,'OWNER');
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