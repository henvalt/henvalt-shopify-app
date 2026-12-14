-- Fail closed around existing tenant-keyed legacy upserts. Do not adopt
-- historical unscoped identities or infer a store from a caller's metadata.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.shopify_replay_write_receipt(p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid)
RETURNS henvalt.webhook_events LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE w henvalt.webhook_events%ROWTYPE;
BEGIN
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'customers',NULL);
 SELECT we.* INTO w FROM henvalt.background_jobs j JOIN henvalt.webhook_events we ON we.id::text=j.payload->>'webhook_id'
 WHERE j.id=p_job_id AND we.tenant_id=p_tenant_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_RECEIPT_REQUIRED' USING ERRCODE='42501'; END IF;
 RETURN w;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.shopify_replay_write_receipt(uuid,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION henvalt.assert_shopify_legacy_customer_scope(p_tenant_id uuid,p_connection_id uuid,p_shopify_id text,p_email text,p_phone text,p_resolved_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE n integer; foreign_match boolean;
BEGIN
 -- Legacy RPCs match tenant-level identities. Serialize their candidate set
 -- with all customer writers, including non-replay writers; fail on contention
 -- instead of holding an unbounded lock. No HTTP inside this transaction.
 LOCK TABLE henvalt.customers IN SHARE ROW EXCLUSIVE MODE NOWAIT;
 SELECT count(*),coalesce(bool_or(c.shopify_connection_id IS DISTINCT FROM p_connection_id),false)
 INTO n,foreign_match FROM henvalt.customers c WHERE c.tenant_id=p_tenant_id AND
 ((nullif(btrim(p_shopify_id),'') IS NOT NULL AND c.shopify_customer_id=btrim(p_shopify_id))
 OR (nullif(btrim(p_email),'') IS NOT NULL AND lower(btrim(c.email))=lower(btrim(p_email)))
 OR (nullif(btrim(p_phone),'') IS NOT NULL AND btrim(to_jsonb(c)->>'phone')=btrim(p_phone))
 OR c.id=p_resolved_id);
 IF foreign_match OR n>1 OR (p_resolved_id IS NOT NULL AND NOT EXISTS(
  SELECT 1 FROM henvalt.customers c WHERE c.id=p_resolved_id AND c.tenant_id=p_tenant_id AND c.shopify_connection_id=p_connection_id
    AND ((nullif(btrim(p_shopify_id),'') IS NOT NULL AND c.shopify_customer_id=btrim(p_shopify_id))
      OR (nullif(btrim(p_email),'') IS NOT NULL AND lower(btrim(c.email))=lower(btrim(p_email)))
      OR (nullif(btrim(p_phone),'') IS NOT NULL AND btrim(to_jsonb(c)->>'phone')=btrim(p_phone)))))
 THEN RAISE EXCEPTION 'SHOPIFY_LEGACY_CUSTOMER_SCOPE_AMBIGUOUS' USING ERRCODE='42501'; END IF;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.assert_shopify_legacy_customer_scope(uuid,uuid,text,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION henvalt.upsert_customer_fenced(
  p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid,
  p_shopify_customer_id text,p_email text,p_phone text,p_first_name text,p_last_name text,
  p_email_consent boolean,p_whatsapp_consent boolean,p_sms_consent boolean,p_metadata jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE w henvalt.webhook_events%ROWTYPE; v_id uuid; v_meta jsonb; v_customer text; v_email text; v_phone text; v_signed_consent boolean; v_state text; v_block_grant boolean;
BEGIN
 w:=henvalt.shopify_replay_write_receipt(p_job_id,p_worker_id,p_lease_id,p_tenant_id);
 v_customer:=coalesce(w.payload#>>'{customer,id}',w.payload->>'customer_id');
 v_email:=coalesce(w.payload#>>'{customer,email}',w.payload->>'email',w.payload->>'email_address');
 v_phone:=coalesce(w.payload#>>'{customer,phone}',w.payload->>'phone');
 IF nullif(btrim(p_shopify_customer_id),'') IS DISTINCT FROM nullif(btrim(v_customer),'')
 OR lower(nullif(btrim(p_email),'')) IS DISTINCT FROM lower(nullif(btrim(v_email),''))
 OR nullif(btrim(p_phone),'') IS DISTINCT FROM nullif(btrim(v_phone),'')
 THEN RAISE EXCEPTION 'SHOPIFY_CUSTOMER_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 PERFORM henvalt.assert_shopify_legacy_customer_scope(p_tenant_id,w.shopify_connection_id,p_shopify_customer_id,p_email,p_phone,nullif(p_metadata->>'resolved_customer_id','')::uuid);
 -- Checkout-level buyer_accepts_marketing is not global customer consent.
 v_state:=lower(coalesce(w.payload#>>'{customer,email_marketing_consent,state}',w.payload#>>'{email_marketing_consent,state}'));
 IF v_state IS NOT NULL THEN v_signed_consent:=(v_state='subscribed');
 ELSIF jsonb_typeof(w.payload#>'{customer,accepts_marketing}')='boolean' THEN v_signed_consent:=(w.payload#>>'{customer,accepts_marketing}')::boolean;
 END IF;
 IF p_email_consent IS NOT NULL AND p_email_consent IS DISTINCT FROM v_signed_consent THEN
  RAISE EXCEPTION 'SHOPIFY_CUSTOMER_CONSENT_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 -- A checkout snapshot cannot resurrect a previously withdrawn consent.
 SELECT EXISTS(SELECT 1 FROM henvalt.customers c WHERE c.tenant_id=p_tenant_id AND c.shopify_connection_id=w.shopify_connection_id AND c.email_consent IS FALSE
   AND (c.shopify_customer_id=p_shopify_customer_id OR (p_email IS NOT NULL AND lower(c.email)=lower(p_email)))) INTO v_block_grant;
 IF v_block_grant AND p_email_consent IS TRUE THEN p_email_consent:=NULL; END IF;
 v_meta:=coalesce(p_metadata,'{}'::jsonb)||jsonb_build_object('shopify_connection_id',w.shopify_connection_id,'shop_domain',w.metadata->>'shop_domain');
 v_id:=henvalt.upsert_customer(p_tenant_id,p_shopify_customer_id,p_email,p_phone,p_first_name,p_last_name,p_email_consent,p_whatsapp_consent,p_sms_consent,v_meta);
 IF v_id IS NULL THEN RAISE EXCEPTION 'SHOPIFY_CUSTOMER_WRITE_RESULT_MISSING' USING ERRCODE='23514'; END IF;
 IF v_block_grant AND EXISTS(SELECT 1 FROM henvalt.customers WHERE id=v_id AND email_consent IS TRUE) THEN RAISE EXCEPTION 'SHOPIFY_CUSTOMER_CONSENT_REGRANT_BLOCKED' USING ERRCODE='42501'; END IF;
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'customers',v_id);
 RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.upsert_checkout_fenced(
 p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid,p_shopify_checkout_id text,
 p_customer_id uuid,p_checkout_token text,p_session_reference text,p_email text,
 p_total_value numeric,p_currency character,p_status text,p_metadata jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE w henvalt.webhook_events%ROWTYPE; v_id uuid; v_meta jsonb; v_ref text; v_token text; v_resolved uuid; v_customer text; v_email text;
BEGIN
 w:=henvalt.shopify_replay_write_receipt(p_job_id,p_worker_id,p_lease_id,p_tenant_id);
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'customers',p_customer_id);
 IF lower(w.topic) NOT LIKE '%checkout%' AND lower(w.topic) NOT LIKE '%cart%' THEN RAISE EXCEPTION 'SHOPIFY_CHECKOUT_TOPIC_REQUIRED' USING ERRCODE='42501'; END IF;
 v_ref:=coalesce(w.payload->>'checkout_id',w.payload#>>'{commerce,checkout_id}',w.payload->>'id',CASE WHEN lower(w.topic) LIKE '%checkout%' THEN w.payload->>'token' END);
 v_token:=coalesce(w.payload->>'token',w.payload#>>'{commerce,checkout_token}');
 IF nullif(btrim(p_shopify_checkout_id),'') IS DISTINCT FROM nullif(btrim(v_ref),'') OR nullif(btrim(v_ref),'') IS NULL
 OR nullif(btrim(p_checkout_token),'') IS DISTINCT FROM nullif(btrim(v_token),'')
 OR nullif(btrim(p_session_reference),'') IS DISTINCT FROM nullif(btrim(v_token),'')
 THEN RAISE EXCEPTION 'SHOPIFY_CHECKOUT_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 v_customer:=coalesce(w.payload#>>'{customer,id}',w.payload->>'customer_id');
 v_email:=coalesce(w.payload#>>'{customer,email}',w.payload->>'email',w.payload->>'email_address');
 IF p_customer_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM henvalt.customers c WHERE c.id=p_customer_id AND c.tenant_id=p_tenant_id AND c.shopify_connection_id=w.shopify_connection_id
   AND ((v_customer IS NOT NULL AND c.shopify_customer_id=v_customer) OR (v_customer IS NULL AND v_email IS NOT NULL AND lower(c.email)=lower(v_email))))
 THEN RAISE EXCEPTION 'SHOPIFY_CHECKOUT_CUSTOMER_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 v_resolved:=nullif(p_metadata->>'resolved_checkout_id','')::uuid;
 LOCK TABLE henvalt.checkouts IN SHARE ROW EXCLUSIVE MODE NOWAIT;
 IF EXISTS(SELECT 1 FROM henvalt.checkouts c WHERE c.tenant_id=p_tenant_id AND c.shopify_connection_id IS DISTINCT FROM w.shopify_connection_id AND
 (c.shopify_checkout_id=p_shopify_checkout_id OR (nullif(p_checkout_token,'') IS NOT NULL AND (c.session_reference=p_checkout_token OR to_jsonb(c)->>'checkout_token'=p_checkout_token)) OR c.id=v_resolved))
 OR (v_resolved IS NOT NULL AND NOT EXISTS(SELECT 1 FROM henvalt.checkouts c WHERE c.id=v_resolved AND c.tenant_id=p_tenant_id AND c.shopify_connection_id=w.shopify_connection_id
 AND (c.shopify_checkout_id=p_shopify_checkout_id OR (nullif(p_checkout_token,'') IS NOT NULL AND (c.session_reference=p_checkout_token OR to_jsonb(c)->>'checkout_token'=p_checkout_token)))))
 THEN RAISE EXCEPTION 'SHOPIFY_LEGACY_CHECKOUT_SCOPE_AMBIGUOUS' USING ERRCODE='42501'; END IF;
 v_meta:=coalesce(p_metadata,'{}'::jsonb)||jsonb_build_object('shopify_connection_id',w.shopify_connection_id,'shop_domain',w.metadata->>'shop_domain');
 v_id:=henvalt.upsert_checkout(p_tenant_id,p_shopify_checkout_id,p_customer_id,p_checkout_token,p_session_reference,p_email,p_total_value,p_currency,p_status,v_meta);
 IF v_id IS NULL THEN RAISE EXCEPTION 'SHOPIFY_CHECKOUT_WRITE_RESULT_MISSING' USING ERRCODE='23514'; END IF;
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'checkouts',v_id);
 RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.apply_shopify_email_consent_update_fenced(
  p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid,
  p_shopify_customer_id text,p_email text,p_email_consent boolean,p_metadata jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE w henvalt.webhook_events%ROWTYPE; v_result jsonb; v_meta jsonb; v_state text; v_customer text; v_email text; v_id uuid;
BEGIN
 w:=henvalt.shopify_replay_write_receipt(p_job_id,p_worker_id,p_lease_id,p_tenant_id);
 IF lower(w.topic) NOT IN ('customers/email_marketing_consent/update','customers_email_marketing_consent/update','customers_email_marketing_consent_update') THEN
  RAISE EXCEPTION 'SHOPIFY_CONSENT_TOPIC_REQUIRED' USING ERRCODE='42501'; END IF;
 v_customer:=coalesce(w.payload#>>'{customer,id}',w.payload->>'customer_id',w.payload->>'id');
 v_email:=coalesce(w.payload#>>'{customer,email}',w.payload->>'email',w.payload->>'email_address');
 v_state:=lower(coalesce(w.payload#>>'{customer,email_marketing_consent,state}',w.payload#>>'{email_marketing_consent,state}'));
 IF v_state IS NULL OR v_state NOT IN ('subscribed','unsubscribed','not_subscribed','pending','invalid','redacted')
 OR p_email_consent IS DISTINCT FROM (v_state='subscribed')
 OR nullif(btrim(p_shopify_customer_id),'') IS DISTINCT FROM nullif(btrim(v_customer),'')
 OR lower(nullif(btrim(p_email),'')) IS DISTINCT FROM lower(nullif(btrim(v_email),''))
 THEN RAISE EXCEPTION 'SHOPIFY_CONSENT_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 PERFORM henvalt.assert_shopify_legacy_customer_scope(p_tenant_id,w.shopify_connection_id,p_shopify_customer_id,p_email,NULL,NULL);
 v_meta:=coalesce(p_metadata,'{}'::jsonb)||jsonb_build_object('shopify_connection_id',w.shopify_connection_id,'shop_domain',w.metadata->>'shop_domain',
 'consent_state',v_state,'consent_updated_at',coalesce(w.payload#>>'{customer,email_marketing_consent,consent_updated_at}',w.payload#>>'{email_marketing_consent,consent_updated_at}'));
 v_result:=henvalt.apply_shopify_email_consent_update(p_tenant_id,p_shopify_customer_id,p_email,p_email_consent,v_meta);
 v_id:=nullif(v_result->>'customer_id','')::uuid;
 IF v_id IS NULL THEN RAISE EXCEPTION 'SHOPIFY_CONSENT_WRITE_RESULT_MISSING' USING ERRCODE='23514'; END IF;
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'customers',v_id);
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION henvalt.upsert_customer_fenced(uuid,text,uuid,uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb),henvalt.upsert_checkout_fenced(uuid,text,uuid,uuid,text,uuid,text,text,text,numeric,character,text,jsonb),henvalt.apply_shopify_email_consent_update_fenced(uuid,text,uuid,uuid,text,text,boolean,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.upsert_customer_fenced(uuid,text,uuid,uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb),henvalt.upsert_checkout_fenced(uuid,text,uuid,uuid,text,uuid,text,text,text,numeric,character,text,jsonb),henvalt.apply_shopify_email_consent_update_fenced(uuid,text,uuid,uuid,text,text,boolean,jsonb) TO service_role;
COMMIT;
