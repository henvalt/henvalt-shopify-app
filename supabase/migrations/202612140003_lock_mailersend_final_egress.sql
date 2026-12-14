-- Dedicated direct PostgreSQL transaction boundary. The existing generation
-- marker is committed BEFORE this guard; never roll it back on HTTP failure.
-- SHARE table locks deliberately protect predicate reads, including new suppression
-- inserts, order inserts and config rotation (row locks alone cannot do that).
-- NOWAIT fails closed under contention; the caller holds the transaction until
-- bounded HTTP dispatch finishes. No transaction is held between queued jobs.
BEGIN;
DO $role$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='henvalt_delivery_egress') THEN
   CREATE ROLE henvalt_delivery_egress NOLOGIN NOINHERIT;
 END IF;
END $role$;
GRANT USAGE ON SCHEMA henvalt TO henvalt_delivery_egress;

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
   henvalt.opportunities,henvalt.orders,henvalt.provider_configs,henvalt.provider_send_control,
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
REVOKE ALL ON FUNCTION henvalt.authorize_mailersend_locked_egress(uuid,uuid,text,text,text,text,text,text,text,uuid,text,integer)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION henvalt.authorize_mailersend_locked_egress(uuid,uuid,text,text,text,text,text,text,text,uuid,text,integer)
 TO henvalt_delivery_egress;
COMMIT;
