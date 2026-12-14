-- Explicit adapter seam: legacy upsert bodies are absent from tracked
-- migrations. These intentionally tenant-keyed adapters exercise pre/post
-- enforcement, not the actual legacy implementation. Consent cascade below
-- is loaded verbatim from the existing tracked migration.
BEGIN;
ALTER TABLE henvalt.customers ADD COLUMN IF NOT EXISTS metadata jsonb NOT NULL DEFAULT '{}',ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();
ALTER TABLE henvalt.recovery_sequences ADD COLUMN IF NOT EXISTS ended_at timestamptz,ADD COLUMN IF NOT EXISTS updated_at timestamptz DEFAULT now();
ALTER TABLE henvalt.recovery_interventions ADD COLUMN IF NOT EXISTS cancelled_at timestamptz;
CREATE FUNCTION henvalt.upsert_customer(p_tenant_id uuid,p_shopify_customer_id text,p_email text,p_phone text,p_first_name text,p_last_name text,p_email_consent boolean,p_whatsapp_consent boolean,p_sms_consent boolean,p_metadata jsonb)
RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v uuid;
BEGIN
 SELECT id INTO v FROM henvalt.customers WHERE tenant_id=p_tenant_id AND (shopify_customer_id=p_shopify_customer_id OR lower(email)=lower(p_email)) LIMIT 1;
 IF v IS NULL THEN
  INSERT INTO henvalt.customers(tenant_id,shopify_customer_id,email,email_consent,shopify_connection_id,metadata) VALUES(p_tenant_id,p_shopify_customer_id,p_email,p_email_consent,(p_metadata->>'shopify_connection_id')::uuid,p_metadata) RETURNING id INTO v;
 ELSE UPDATE henvalt.customers SET email_consent=coalesce(p_email_consent,email_consent),metadata=p_metadata WHERE id=v;
 END IF;
 RETURN v;
END;
$fn$;
CREATE FUNCTION henvalt.upsert_checkout(p_tenant_id uuid,p_shopify_checkout_id text,p_customer_id uuid,p_checkout_token text,p_session_reference text,p_email text,p_total_value numeric,p_currency character,p_status text,p_metadata jsonb)
RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE v uuid;
BEGIN
 SELECT id INTO v FROM henvalt.checkouts WHERE tenant_id=p_tenant_id AND shopify_checkout_id=p_shopify_checkout_id LIMIT 1;
 IF v IS NULL THEN INSERT INTO henvalt.checkouts(tenant_id,shopify_checkout_id,customer_id,session_reference,shopify_connection_id,created_at,updated_at,metadata) VALUES(p_tenant_id,p_shopify_checkout_id,p_customer_id,p_session_reference,(p_metadata->>'shopify_connection_id')::uuid,now(),now(),p_metadata) RETURNING id INTO v;
 ELSE UPDATE henvalt.checkouts SET customer_id=p_customer_id,metadata=p_metadata WHERE id=v; END IF;
 RETURN v;
END;
$fn$;
-- Use the actual tracked consent cascade, without substituting its body.
\i supabase/migrations/20261104055859_consent_revocation_cascade.sql
DO $$
DECLARE r record; j uuid; lease uuid:=gen_random_uuid(); raw jsonb; sig text; c uuid; ck uuid; foreign_c uuid:=gen_random_uuid(); same_c uuid:=gen_random_uuid(); result jsonb;
BEGIN
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
 raw:='{"id":"scope-checkout","token":"scope-token","customer":{"id":"a-customer","email":"a@example.invalid"}}';
 sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
 SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-a.myshopify.com','checkouts/update','legacy-scope-checkout',sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
 j:=r.replay_job_id;
 UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='legacy-scope-worker',locked_at=clock_timestamp(),lease_id=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=j;
 INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,shopify_customer_id,email,email_consent) VALUES(foreign_c,fixture.id(1),fixture.id(13),'foreign-customer','a@example.invalid',true);
 BEGIN
  PERFORM henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',NULL,NULL,NULL,false,NULL,NULL,'{}');
  RAISE EXCEPTION 'foreign email collision accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 IF NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=foreign_c AND email_consent) THEN RAISE EXCEPTION 'foreign customer mutated'; END IF;
 UPDATE henvalt.customers SET email='foreign@example.invalid' WHERE id=foreign_c;
 BEGIN
  PERFORM henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'foreign-customer','foreign@example.invalid',NULL,NULL,NULL,false,NULL,NULL,'{}');
  RAISE EXCEPTION 'customer substitution accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',NULL,NULL,NULL,true,NULL,NULL,'{}');
  RAISE EXCEPTION 'unsigned consent granted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 c:=henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',NULL,NULL,NULL,NULL,NULL,NULL,jsonb_build_object('shopify_connection_id',fixture.id(13)));
 IF c IS DISTINCT FROM fixture.id(21) OR NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=c AND metadata->>'shopify_connection_id'=fixture.id(11)::text) THEN RAISE EXCEPTION 'authorized customer failed'; END IF;
 INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,shopify_customer_id,email,email_consent) VALUES(same_c,fixture.id(1),fixture.id(11),'different-same-store','different@example.invalid',true);
 BEGIN
  PERFORM henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',NULL,NULL,NULL,NULL,NULL,NULL,jsonb_build_object('resolved_customer_id',same_c));
  RAISE EXCEPTION 'same-store resolved identity substitution accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM henvalt.upsert_checkout_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'scope-checkout',same_c,'scope-token','scope-token',NULL,42,'USD',NULL,'{}');
  RAISE EXCEPTION 'same-store checkout customer substitution accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 INSERT INTO henvalt.checkouts(tenant_id,shopify_connection_id,shopify_checkout_id,customer_id,created_at,updated_at) VALUES(fixture.id(1),fixture.id(13),'scope-checkout',foreign_c,now(),now());
 BEGIN
  PERFORM henvalt.upsert_checkout_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'scope-checkout',c,'scope-token','scope-token',NULL,42,'USD',NULL,'{}');
  RAISE EXCEPTION 'foreign checkout collision accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 DELETE FROM henvalt.checkouts WHERE shopify_connection_id=fixture.id(13) AND shopify_checkout_id='scope-checkout';
 ck:=henvalt.upsert_checkout_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'scope-checkout',c,'scope-token','scope-token',NULL,42,'USD',NULL,'{}');
 IF NOT EXISTS(SELECT 1 FROM henvalt.checkouts WHERE id=ck AND customer_id=c AND shopify_connection_id=fixture.id(11)) THEN RAISE EXCEPTION 'authorized checkout failed'; END IF;
 BEGIN
  PERFORM henvalt.apply_shopify_email_consent_update_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',true,'{}');
  RAISE EXCEPTION 'checkout granted explicit consent';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 raw:='{"id":"a-customer","email":"a@example.invalid","email_marketing_consent":{"state":"unsubscribed","consent_updated_at":"2026-11-30T00:00:00Z"}}';
 sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
 SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-a.myshopify.com','customers/email_marketing_consent/update','legacy-scope-consent',sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
 j:=r.replay_job_id;
 UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='legacy-scope-worker',locked_at=clock_timestamp(),lease_id=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=j;
 BEGIN
  PERFORM henvalt.apply_shopify_email_consent_update_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',true,'{}');
  RAISE EXCEPTION 'signed unsubscribe converted to consent';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.delivery_requests SET status='PENDING' WHERE id=fixture.id(71);
 result:=henvalt.apply_shopify_email_consent_update_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',false,'{}');
 IF result->>'customer_id' IS DISTINCT FROM c::text OR NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=c AND email_consent=false)
 OR NOT EXISTS(SELECT 1 FROM henvalt.opportunities WHERE id=fixture.id(41) AND status='SUPPRESSED')
 OR NOT EXISTS(SELECT 1 FROM henvalt.delivery_requests WHERE id=fixture.id(71) AND status='REJECTED')
 OR NOT EXISTS(SELECT 1 FROM henvalt.recovery_sequences WHERE id=fixture.id(51) AND status='CANCELLED')
 OR NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=foreign_c AND email_consent)
 OR NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=fixture.id(22) AND email_consent)
 THEN RAISE EXCEPTION 'consent cascade/isolation failed'; END IF;
 -- A delayed, validly signed checkout may contain the earlier subscribed
 -- snapshot. It must not re-grant consent after the explicit unsubscribe.
 raw:='{"id":"late-checkout","token":"late-token","customer":{"id":"a-customer","email":"a@example.invalid","email_marketing_consent":{"state":"subscribed","consent_updated_at":"2026-11-01T00:00:00Z"}}}';
 sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
 SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-a.myshopify.com','checkouts/update','legacy-scope-delayed-checkout',sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
 j:=r.replay_job_id;
 UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='legacy-scope-worker',locked_at=clock_timestamp(),lease_id=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=j;
 IF henvalt.upsert_customer_fenced(j,'legacy-scope-worker',lease,fixture.id(1),'a-customer','a@example.invalid',NULL,NULL,NULL,true,NULL,NULL,'{}') IS DISTINCT FROM c
 OR NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=c AND email_consent IS FALSE)
 THEN RAISE EXCEPTION 'delayed checkout restored consent'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.customers WHERE id=same_c AND email_consent IS TRUE) THEN RAISE EXCEPTION 'unrelated same-store consent mutated'; END IF;
 RAISE NOTICE 'PASS legacy fenced customer and checkout collision rejection, same-store identity substitution, authoritative scope, signed consent state/topic, actual queued-delivery rejection and cascade, stale checkout cannot restore consent (legacy upsert adapters)';
END $$;
ROLLBACK;
