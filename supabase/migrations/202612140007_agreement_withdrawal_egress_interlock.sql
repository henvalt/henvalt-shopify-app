-- Owner withdrawal, immutable commercial evidence and a fail-closed final send guard.
-- Existing usage reservations remain in their original settlement/reconciliation paths.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.guard_performance_agreement_history()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
BEGIN
 IF TG_OP='DELETE' THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_HISTORY_IMMUTABLE' USING ERRCODE='23514'; END IF;
 IF TG_OP='INSERT' THEN
   IF NEW.status<>'OFFERED' OR NEW.accepted_by IS NOT NULL THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_MUST_BE_OFFERED_FIRST' USING ERRCODE='23514'; END IF;
   RETURN NEW;
 END IF;
 IF (NEW.id,NEW.tenant_id,NEW.shopify_connection_id,NEW.agreement_version,NEW.terms_url,NEW.terms_sha256,NEW.henvalt_percentage,NEW.currency,NEW.provider_subscription_id,NEW.usage_line_item_id,NEW.offered_at)
 IS DISTINCT FROM
 (OLD.id,OLD.tenant_id,OLD.shopify_connection_id,OLD.agreement_version,OLD.terms_url,OLD.terms_sha256,OLD.henvalt_percentage,OLD.currency,OLD.provider_subscription_id,OLD.usage_line_item_id,OLD.offered_at) THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_TERMS_IMMUTABLE' USING ERRCODE='23514';
 END IF;
 IF OLD.status='TERMINATED' AND NEW IS DISTINCT FROM OLD THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_TERMINATION_IMMUTABLE' USING ERRCODE='23514';
 END IF;
 IF OLD.status='ACCEPTED' AND (NEW.status NOT IN ('ACCEPTED','TERMINATED') OR
   (NEW.accepted_by,NEW.accepted_at,NEW.effective_at) IS DISTINCT FROM (OLD.accepted_by,OLD.accepted_at,OLD.effective_at)) THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_ACCEPTANCE_IMMUTABLE' USING ERRCODE='23514';
 END IF;
 IF OLD.status='OFFERED' AND NEW.status='ACCEPTED' THEN
   IF NEW.accepted_by IS DISTINCT FROM auth.uid() OR NEW.accepted_by IS NULL OR NEW.accepted_at<OLD.offered_at
      OR NEW.accepted_at>clock_timestamp() OR NEW.effective_at IS DISTINCT FROM NEW.accepted_at
      OR NOT EXISTS(SELECT 1 FROM henvalt.tenant_memberships tm WHERE tm.tenant_id=OLD.tenant_id AND tm.user_id=NEW.accepted_by AND tm.role::text='OWNER')
   THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_OWNER_ACCEPTANCE_REQUIRED' USING ERRCODE='23514'; END IF;
 ELSIF (NEW.accepted_by,NEW.accepted_at,NEW.effective_at) IS DISTINCT FROM (OLD.accepted_by,OLD.accepted_at,OLD.effective_at) THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_ACCEPTANCE_IMMUTABLE' USING ERRCODE='23514';
 END IF;
 IF NEW.status='TERMINATED' AND (NEW.terminated_at<coalesce(OLD.accepted_at,OLD.offered_at) OR nullif(btrim(NEW.termination_reason),'') IS NULL) THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_TERMINATION_EVIDENCE_REQUIRED' USING ERRCODE='23514';
 END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.guard_performance_agreement_history() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS guard_performance_agreement_history ON henvalt.performance_agreements;
CREATE TRIGGER guard_performance_agreement_history BEFORE INSERT OR UPDATE OR DELETE ON henvalt.performance_agreements
 FOR EACH ROW EXECUTE FUNCTION henvalt.guard_performance_agreement_history();

CREATE OR REPLACE FUNCTION henvalt.withdraw_performance_agreement(p_connection_id uuid,p_agreement_id uuid,p_version text,p_terms_sha256 text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; a henvalt.performance_agreements%ROWTYPE; v_now timestamptz;
BEGIN
 v_tenant:=henvalt.lock_performance_agreement_workspace(p_connection_id,true);
 SELECT * INTO a FROM henvalt.performance_agreements WHERE id=p_agreement_id AND tenant_id=v_tenant AND shopify_connection_id=p_connection_id FOR UPDATE;
 IF NOT FOUND OR a.agreement_version IS DISTINCT FROM p_version OR a.terms_sha256 IS DISTINCT FROM p_terms_sha256 THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_WITHDRAWAL_SCOPE_MISMATCH' USING ERRCODE='23514';
 END IF;
 IF a.status='TERMINATED' AND a.termination_reason='merchant_withdrawal' THEN RETURN henvalt.merchant_performance_agreement(p_connection_id); END IF;
 IF a.status<>'ACCEPTED' THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_WITHDRAWAL_STALE' USING ERRCODE='23514'; END IF;
 v_now:=clock_timestamp();
 UPDATE henvalt.performance_agreements SET status='TERMINATED',terminated_at=v_now,termination_reason='merchant_withdrawal' WHERE id=a.id;
 -- Stop recovery without altering or cancelling the actual Shopify subscription.
 UPDATE henvalt.tenants SET settings=jsonb_set(coalesce(settings,'{}'::jsonb),'{henvalt_app}',
   (CASE WHEN jsonb_typeof(settings->'henvalt_app')='object' THEN settings->'henvalt_app' ELSE '{}'::jsonb END)||'{"recoveryEnabled":false}'::jsonb,true)
 WHERE id=v_tenant;
 INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload)
 VALUES(v_tenant,'PERFORMANCE_AGREEMENT_WITHDRAWN','PERFORMANCE_AGREEMENT',a.id,'MERCHANT',auth.uid()::text,
 jsonb_build_object('connectionId',p_connection_id,'version',p_version,'withdrawnAt',v_now));
 RETURN henvalt.merchant_performance_agreement(p_connection_id);
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.withdraw_performance_agreement(uuid,uuid,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION henvalt.withdraw_performance_agreement(uuid,uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION henvalt.eligible_performance_agreement(p_ledger_entry_id uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY INVOKER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
 SELECT pa.id FROM henvalt.revenue_ledger rl
 JOIN henvalt.orders o ON o.id=rl.order_id AND o.tenant_id=rl.tenant_id AND o.shopify_connection_id=rl.shopify_connection_id
 JOIN henvalt.order_attributions oa ON oa.id=rl.attribution_id AND oa.tenant_id=rl.tenant_id AND oa.order_id=o.id AND oa.shopify_connection_id=rl.shopify_connection_id
 JOIN henvalt.shopify_connections sc ON sc.id=rl.shopify_connection_id AND sc.tenant_id=rl.tenant_id
 JOIN henvalt.tenants t ON t.id=rl.tenant_id
 JOIN henvalt.billing_accounts ba ON ba.tenant_id=rl.tenant_id
 JOIN henvalt.performance_agreements pa ON pa.tenant_id=rl.tenant_id AND pa.shopify_connection_id=sc.id
 JOIN henvalt.canonical_events ce ON ce.id::text=coalesce(o.metadata->>'last_event_id',o.metadata->>'source_event_id')
  AND ce.tenant_id=rl.tenant_id AND ce.shopify_connection_id=sc.id
 JOIN henvalt.webhook_events w ON w.id=ce.webhook_event_id AND w.tenant_id=ce.tenant_id AND w.shopify_connection_id=sc.id
 WHERE rl.id=p_ledger_entry_id AND rl.entry_type='RECOVERY' AND rl.billable IS TRUE AND rl.attribution_confidence='CONFIRMED'
  AND henvalt.confirmed_attribution_evidence(oa)
  AND oa.attribution_confidence='CONFIRMED' AND oa.tracking_token_matched IS TRUE AND rl.amount=oa.attributed_value
  AND EXISTS (
   SELECT 1 FROM henvalt.tracking_tokens tt
   JOIN henvalt.recovery_interventions ri ON ri.id=tt.intervention_id AND ri.tenant_id=tt.tenant_id
   JOIN henvalt.opportunities op ON op.id=oa.opportunity_id AND op.tenant_id=oa.tenant_id
   WHERE tt.tenant_id=rl.tenant_id AND tt.token=o.tracking_token AND ri.id=oa.matched_intervention_id
     AND ri.shopify_connection_id=sc.id AND ri.opportunity_id=op.id AND op.shopify_connection_id=sc.id
     AND oa.metadata->>'tracking_token_id'=tt.id::text
     AND ((o.checkout_id IS NOT NULL AND op.checkout_id=o.checkout_id) OR (o.customer_id IS NOT NULL AND op.customer_id=o.customer_id))
     AND (o.customer_id IS NULL OR op.customer_id=o.customer_id)
     AND tt.created_at<=o.ordered_at AND tt.expires_at>=o.ordered_at
     AND (op.expires_at IS NULL OR op.expires_at>=o.ordered_at)
     AND coalesce(ri.delivered_at,ri.sent_at)<=o.ordered_at
     AND EXISTS(SELECT 1 FROM henvalt.audit_log al WHERE al.tenant_id=tt.tenant_id AND al.event_name='recovery_link_clicked'
       AND al.entity_type='tracking_token' AND al.entity_id=tt.id AND al.created_at<=o.ordered_at AND al.created_at>=coalesce(ri.sent_at,ri.delivered_at))
     AND EXISTS(SELECT 1 FROM henvalt.delivery_requests dr WHERE dr.tenant_id=rl.tenant_id AND dr.shopify_connection_id=sc.id
       AND dr.intervention_id=ri.id AND dr.status IN ('ACCEPTED','DELIVERED') AND dr.created_at<=o.ordered_at)
  )
  AND rl.shopify_connection_id=henvalt.reporting_ledger_connection(rl.tenant_id,rl.order_id,rl.opportunity_id,rl.recovery_id,rl.attribution_id)
  AND rl.amount>0 AND rl.amount<=o.total_value AND rl.amount::text NOT IN ('NaN','Infinity','-Infinity')
  AND o.financial_status='paid' AND o.cancelled_at IS NULL AND coalesce(o.metadata->>'synthetic_order','false')<>'true'
  AND coalesce(o.metadata->>'identity_conflict','false')<>'true'
  AND w.source='shopify' AND ce.source='shopify' AND w.metadata->>'ingress_hmac_verified'='true'
  AND w.topic IN ('orders/create','orders/paid','orders/updated') AND lower(w.metadata->>'shop_domain')=lower(sc.shop_domain)
  AND coalesce(w.payload->>'id',w.payload->>'order_id')=o.shopify_order_id
  AND coalesce(w.payload->>'test','false')<>'true' AND coalesce(w.metadata->>'test_only','false')<>'true'
  AND sc.active AND sc.reauth_required_at IS NULL AND t.status='ACTIVE'
  AND (SELECT count(*) FROM henvalt.shopify_connections c WHERE c.tenant_id=sc.tenant_id AND c.active)=1
  AND ba.provider='SHOPIFY' AND ba.status='ACTIVE' AND ba.test_mode IS FALSE AND ba.activated_at IS NOT NULL AND ba.cancelled_at IS NULL
  AND pa.status='ACCEPTED' AND pa.accepted_by IS NOT NULL AND pa.accepted_at IS NOT NULL AND pa.terminated_at IS NULL
  AND o.ordered_at>=pa.effective_at AND o.ordered_at>=pa.accepted_at AND o.ordered_at>=ba.activated_at
  AND pa.provider_subscription_id=ba.provider_subscription_id AND pa.usage_line_item_id=ba.usage_line_item_id
  AND pa.henvalt_percentage=ba.henvalt_percentage AND pa.currency=ba.currency AND pa.currency=rl.currency AND pa.currency=o.currency
$fn$;
REVOKE ALL ON FUNCTION henvalt.eligible_performance_agreement(uuid) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION henvalt.authorize_mailersend_locked_egress(
 p_tenant_id uuid,p_delivery_request_id uuid,p_to text,p_from_email text,
 p_from_name text,p_reply_to text,p_subject text,p_html_body text,p_text_body text,
 p_retry_job_id uuid,p_retry_worker_id text,p_generation_number integer
) RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path=pg_catalog,henvalt,vault,pg_temp
AS $fn$
DECLARE
 v_dr henvalt.delivery_requests%ROWTYPE;
 v_account henvalt.billing_accounts%ROWTYPE;
 v_cycle_start timestamptz;
 v_eligible_until timestamptz;
 v_token text;
 v_config_ref text;
 v_sender_count integer;
 v_now timestamptz;
BEGIN
 -- Only a dedicated database login granted this role may use the guard.
 -- Neither anon, authenticated nor service-role PostgREST is granted execution.
 IF NOT pg_has_role(session_user,'henvalt_delivery_egress','MEMBER') THEN
   RAISE EXCEPTION 'LOCKED_EGRESS_ROLE_REQUIRED' USING ERRCODE='42501';
 END IF;
 IF current_setting('transaction_isolation') <> 'read committed' THEN
   RAISE EXCEPTION 'LOCKED_EGRESS_READ_COMMITTED_REQUIRED' USING ERRCODE='25001';
 END IF;

 -- All authoritative mutable inputs read by this guard or its existing
 -- eligibility/envelope helpers. Held in the SAME transaction as provider IO.
 LOCK TABLE henvalt.background_jobs,henvalt.billing_accounts,henvalt.billing_measurements,
   henvalt.canonical_events,henvalt.checkouts,henvalt.communication_jurisdiction_policies,
   henvalt.country_code_registry,henvalt.customer_conversations,henvalt.customers,
   henvalt.delivery_requests,henvalt.delivery_retry_jobs,henvalt.email_suppressions,
   henvalt.email_usage_measurements,henvalt.email_usage_reservations,henvalt.messages,
   henvalt.opportunities,henvalt.orders,henvalt.performance_agreements,henvalt.provider_configs,henvalt.provider_send_control,
   henvalt.recovery_interventions,henvalt.recovery_sequences,henvalt.sending_identities,
   henvalt.session_aliases,henvalt.shopify_connections,henvalt.tenants,vault.secrets
   IN SHARE MODE NOWAIT;
 v_now:=clock_timestamp();
 SELECT * INTO v_dr FROM henvalt.delivery_requests
 WHERE id=p_delivery_request_id AND tenant_id=p_tenant_id;
 IF NOT FOUND OR v_dr.shopify_connection_id IS NULL OR v_dr.status<>'UNKNOWN'
    OR v_dr.provider_claimed_at IS NULL OR v_dr.provider_egress_started_at IS NULL
    OR v_dr.provider_egress_started_at < v_now-interval '15 seconds'
    OR v_dr.channel<>'EMAIL' OR lower(v_dr.provider)<>'mailersend'
    OR v_dr.generation_number IS DISTINCT FROM p_generation_number THEN RETURN NULL; END IF;

 -- Tenant-level sender configuration is unambiguous only for one active shop.
 -- Require exact lineage, including connection identity on every recovery parent.
 SELECT o.expires_at INTO v_eligible_until
 FROM henvalt.opportunities o
 JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id
   AND c.shopify_connection_id=o.shopify_connection_id
 JOIN henvalt.recovery_sequences rs ON rs.id=v_dr.recovery_id AND rs.opportunity_id=o.id
   AND rs.tenant_id=o.tenant_id AND rs.shopify_connection_id=o.shopify_connection_id
 JOIN henvalt.recovery_interventions ri ON ri.id=v_dr.intervention_id AND ri.sequence_id=rs.id
   AND ri.opportunity_id=o.id AND ri.tenant_id=o.tenant_id AND ri.shopify_connection_id=o.shopify_connection_id
 JOIN henvalt.shopify_connections sc ON sc.id=o.shopify_connection_id AND sc.tenant_id=o.tenant_id
 JOIN henvalt.messages m ON m.id=v_dr.message_reference AND m.tenant_id=o.tenant_id AND m.intervention_id=ri.id
 WHERE o.id=v_dr.opportunity_id AND o.tenant_id=p_tenant_id AND o.shopify_connection_id=v_dr.shopify_connection_id
   AND o.status='ELIGIBLE' AND c.email_consent IS TRUE
   AND rs.status IN ('ACTIVE','SCHEDULED') AND ri.status='SENDING' AND ri.delivery_frozen_at IS NULL
   AND sc.active IS TRUE AND sc.reauth_required_at IS NULL AND coalesce(m.metadata->>'test_only','false')<>'true'
   AND (SELECT count(*) FROM henvalt.shopify_connections s WHERE s.tenant_id=p_tenant_id AND s.active IS TRUE)=1;
 IF NOT FOUND OR v_eligible_until IS NULL OR v_eligible_until<=v_now+interval '8 seconds'
    OR henvalt.evaluate_eligibility(v_dr.opportunity_id) IS DISTINCT FROM 'ELIGIBLE'::henvalt.opportunity_status
    OR henvalt.provider_sending_is_enabled() IS NOT TRUE
    OR EXISTS(SELECT 1 FROM henvalt.delivery_requests newer WHERE newer.tenant_id=p_tenant_id
      AND newer.intervention_id=v_dr.intervention_id AND newer.generation_number>v_dr.generation_number)
    OR henvalt.assert_mailersend_delivery_envelope(p_tenant_id,p_delivery_request_id,p_to,p_from_email,
      p_from_name,p_reply_to,p_subject,p_html_body,p_text_body) IS NOT TRUE THEN RETURN NULL; END IF;

 IF p_generation_number IN (2,3) THEN
   IF p_retry_job_id IS NULL OR p_retry_worker_id IS NULL OR NOT EXISTS(
     SELECT 1 FROM henvalt.background_jobs j
     JOIN henvalt.delivery_retry_jobs rj ON rj.job_id=j.id AND rj.tenant_id=j.tenant_id
     WHERE j.id=p_retry_job_id AND j.tenant_id=p_tenant_id AND j.job_type='execute_delivery_retry_generation'
       AND j.status='CLAIMED' AND j.locked_by=p_retry_worker_id
       AND j.locked_at>v_now-interval '890 seconds'
       AND j.payload->>'tenant_id'=p_tenant_id::text
       AND j.payload->>'intervention_id'=v_dr.intervention_id::text
       AND j.payload->>'delivery_request_id'=p_delivery_request_id::text
       AND j.payload->>'generation_number'=p_generation_number::text
       AND rj.intervention_id=v_dr.intervention_id AND rj.delivery_request_id=p_delivery_request_id
   ) THEN RETURN NULL; END IF;
 ELSIF p_generation_number<>1 OR p_retry_job_id IS NOT NULL OR p_retry_worker_id IS NOT NULL THEN RETURN NULL;
 END IF;

 -- Existing quota claim must still be reserved, and its current subscription
 -- and caps must still permit it. Count the current reservation once.
 SELECT * INTO v_account FROM henvalt.billing_accounts WHERE tenant_id=p_tenant_id;
 IF NOT FOUND OR NOT (v_account.status='ACTIVE' OR (v_account.status='PENDING' AND v_account.test_mode IS TRUE))
    OR v_account.monthly_email_limit IS NULL OR v_account.usage_cap_amount IS NULL THEN RETURN NULL; END IF;
 -- A subscription or an old usage reservation alone cannot fund a new send.
 -- The agreement table is covered by the same transaction lock as the HTTP guard.
 IF NOT EXISTS(SELECT 1 FROM henvalt.performance_agreements pa
   WHERE pa.tenant_id=p_tenant_id AND pa.shopify_connection_id=v_dr.shopify_connection_id
     AND pa.status='ACCEPTED' AND pa.accepted_by IS NOT NULL AND pa.effective_at<=v_now
     AND pa.terminated_at IS NULL AND v_account.status='ACTIVE' AND v_account.provider='SHOPIFY'
     AND v_account.test_mode IS FALSE AND v_account.activated_at IS NOT NULL AND v_account.cancelled_at IS NULL
     AND pa.provider_subscription_id=v_account.provider_subscription_id AND pa.usage_line_item_id=v_account.usage_line_item_id
     AND pa.henvalt_percentage=v_account.henvalt_percentage AND pa.currency=v_account.currency)
 THEN RETURN NULL; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.email_usage_reservations eur
   WHERE eur.tenant_id=p_tenant_id AND eur.delivery_request_id=p_delivery_request_id AND eur.status='RESERVED')
   THEN RETURN NULL; END IF;
 v_cycle_start:=coalesce(v_account.activated_at,v_now)+floor(greatest(0,extract(epoch FROM
    (v_now-coalesce(v_account.activated_at,v_now)))/2592000))*interval '30 days';
 IF (SELECT coalesce(sum(bm.henvalt_fee),0) FROM henvalt.billing_measurements bm
       WHERE bm.tenant_id=p_tenant_id AND bm.currency=v_account.currency AND bm.status IN ('MEASURED','BILLED')
       AND bm.created_at>=v_cycle_start AND bm.created_at<v_cycle_start+interval '30 days')>=v_account.usage_cap_amount
    OR (SELECT count(*) FROM henvalt.email_usage_measurements eum WHERE eum.tenant_id=p_tenant_id
       AND eum.created_at>=v_cycle_start AND eum.created_at<v_cycle_start+interval '30 days')
       +(SELECT count(*) FROM henvalt.email_usage_reservations eur WHERE eur.tenant_id=p_tenant_id AND eur.status='RESERVED')
       >v_account.monthly_email_limit THEN RETURN NULL; END IF;

 -- Re-resolve the exact active sender and current Vault reference. Compare the
 -- resulting secret to the claimed one in process, never in SQL logs.
 SELECT count(*),min(pc.credentials_secret_ref) INTO v_sender_count,v_config_ref
 FROM henvalt.sending_identities si
 JOIN henvalt.provider_configs pc ON pc.id=si.provider_config_id AND pc.tenant_id=si.tenant_id
   AND pc.channel=si.channel AND pc.active IS TRUE AND lower(pc.provider)=lower(si.provider)
 WHERE si.tenant_id=p_tenant_id AND si.active IS TRUE AND si.channel=v_dr.channel AND si.delivery_mode=v_dr.delivery_mode
   AND lower(si.provider)='mailersend' AND pc.configuration->>'credential_validated'='true'
   AND lower(si.sender_reference)=lower(p_from_email)
   AND (lower(split_part(si.sender_reference,'@',2))=lower(pc.configuration->>'verified_domain')
      OR lower(split_part(si.sender_reference,'@',2)) LIKE '%.'||lower(pc.configuration->>'verified_domain'));
 IF v_sender_count<>1 OR v_config_ref IS NULL OR v_config_ref!~*'^[0-9a-f-]{36}$' THEN RETURN NULL; END IF;
 SELECT ds.decrypted_secret INTO v_token FROM vault.decrypted_secrets ds WHERE ds.id=v_config_ref::uuid;
 IF v_token IS NULL OR length(v_token)<20 OR length(v_token)>512 THEN RETURN NULL; END IF;
 RETURN v_token;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.authorize_mailersend_locked_egress(uuid,uuid,text,text,text,text,text,text,text,uuid,text,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION henvalt.authorize_mailersend_locked_egress(uuid,uuid,text,text,text,text,text,text,text,uuid,text,integer) TO henvalt_delivery_egress;
COMMIT;
