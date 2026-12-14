-- Explicit commercial authorization, separate from subscription state.
-- No offer or acceptance is seeded, and no terms or rate are invented.
-- The existing billing measurement is the durable reservation (one per ledger).
BEGIN;
CREATE TABLE IF NOT EXISTS henvalt.performance_agreements (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id) ON DELETE RESTRICT,
 shopify_connection_id uuid NOT NULL REFERENCES henvalt.shopify_connections(id) ON DELETE RESTRICT,
 agreement_version text NOT NULL CHECK (length(btrim(agreement_version)) BETWEEN 1 AND 100),
 terms_url text NOT NULL CHECK (terms_url ~ '^https://[^[:space:]]+$' AND length(terms_url)<=2048),
 terms_sha256 text NOT NULL CHECK (terms_sha256 ~ '^[a-f0-9]{64}$'),
 henvalt_percentage numeric(7,4) NOT NULL CHECK(henvalt_percentage>=0 AND henvalt_percentage<=100),
 currency char(3) NOT NULL CHECK(currency::text ~ '^[A-Z]{3}$'),
 provider_subscription_id text NOT NULL,
 usage_line_item_id text NOT NULL,
 status text NOT NULL CHECK(status IN ('OFFERED','ACCEPTED','TERMINATED')),
 offered_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 accepted_by uuid,
 accepted_at timestamptz,
 effective_at timestamptz,
 terminated_at timestamptz,
 termination_reason text,
 UNIQUE(shopify_connection_id,agreement_version),
 CHECK((accepted_by IS NULL AND accepted_at IS NULL AND effective_at IS NULL) OR
       (accepted_by IS NOT NULL AND accepted_at IS NOT NULL AND effective_at>=accepted_at)),
 CHECK(status<>'ACCEPTED' OR (accepted_by IS NOT NULL AND terminated_at IS NULL)),
 CHECK(status<>'OFFERED' OR (accepted_by IS NULL AND terminated_at IS NULL)),
 CHECK(status<>'TERMINATED' OR terminated_at IS NOT NULL)
);
ALTER TABLE henvalt.performance_agreements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON henvalt.performance_agreements FROM PUBLIC,anon,authenticated,service_role;
CREATE UNIQUE INDEX IF NOT EXISTS one_accepted_performance_agreement_per_connection
 ON henvalt.performance_agreements(shopify_connection_id) WHERE status='ACCEPTED';
CREATE UNIQUE INDEX IF NOT EXISTS one_pending_performance_offer_per_connection
 ON henvalt.performance_agreements(shopify_connection_id) WHERE status='OFFERED';

ALTER TABLE henvalt.billing_measurements
 ADD COLUMN IF NOT EXISTS shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id) ON DELETE RESTRICT,
 ADD COLUMN IF NOT EXISTS performance_agreement_id uuid REFERENCES henvalt.performance_agreements(id) ON DELETE RESTRICT;
CREATE INDEX IF NOT EXISTS billing_measurements_connection_idx ON henvalt.billing_measurements(shopify_connection_id,created_at)
 WHERE shopify_connection_id IS NOT NULL;

-- Internal scope check. Use the existing single-active-shop rule because the
-- billing account is tenant-scoped. Merchant actor comes from Auth, never input.
CREATE OR REPLACE FUNCTION henvalt.lock_performance_agreement_workspace(p_connection_id uuid,p_require_owner boolean)
RETURNS uuid LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; v_actor uuid:=auth.uid(); v_role text;
BEGIN
 IF v_actor IS NULL THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_AUTH_REQUIRED' USING ERRCODE='42501'; END IF;
 SELECT sc.tenant_id INTO v_tenant FROM henvalt.shopify_connections sc
 WHERE sc.id=p_connection_id AND sc.active IS TRUE AND sc.reauth_required_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_CONNECTION_REQUIRED' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM henvalt.tenants t WHERE t.id=v_tenant AND t.status='ACTIVE' FOR UPDATE;
 IF NOT FOUND OR (SELECT count(*) FROM henvalt.shopify_connections sc WHERE sc.tenant_id=v_tenant AND sc.active)<>1 THEN
  RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_WORKSPACE_REQUIRED' USING ERRCODE='42501';
 END IF;
 SELECT tm.role::text INTO v_role FROM henvalt.tenant_memberships tm
 WHERE tm.tenant_id=v_tenant AND tm.user_id=v_actor FOR SHARE;
 IF NOT FOUND OR (SELECT count(*) FROM henvalt.tenant_memberships tm WHERE tm.user_id=v_actor)<>1
    OR (p_require_owner AND v_role<>'OWNER') THEN
  RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_MEMBERSHIP_REQUIRED' USING ERRCODE='42501';
 END IF;
 RETURN v_tenant;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.lock_performance_agreement_workspace(uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;

-- Only a trusted operator may register an approved terms document/version.
-- Commercial rate, currency and subscription IDs are copied from the existing
-- server-managed billing account; the merchant cannot submit them.
CREATE OR REPLACE FUNCTION henvalt.offer_performance_agreement(p_connection_id uuid,p_version text,p_terms_url text,p_terms_sha256 text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE v_tenant uuid; a henvalt.billing_accounts%ROWTYPE; old henvalt.performance_agreements%ROWTYPE; result_id uuid;
BEGIN
 SELECT sc.tenant_id INTO v_tenant FROM henvalt.shopify_connections sc WHERE sc.id=p_connection_id AND sc.active AND sc.reauth_required_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_CONNECTION_REQUIRED' USING ERRCODE='23514'; END IF;
 PERFORM 1 FROM henvalt.tenants t WHERE t.id=v_tenant AND t.status='ACTIVE' FOR UPDATE;
 IF NOT FOUND OR (SELECT count(*) FROM henvalt.shopify_connections sc WHERE sc.tenant_id=v_tenant AND sc.active)<>1 THEN
  RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_WORKSPACE_REQUIRED' USING ERRCODE='23514';
 END IF;
 SELECT * INTO a FROM henvalt.billing_accounts WHERE tenant_id=v_tenant AND provider='SHOPIFY' AND status='ACTIVE'
  AND test_mode IS FALSE AND activated_at IS NOT NULL AND cancelled_at IS NULL FOR UPDATE;
 IF NOT FOUND OR nullif(a.provider_subscription_id,'') IS NULL OR nullif(a.usage_line_item_id,'') IS NULL THEN
  RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_ACTIVE_BILLING_REQUIRED' USING ERRCODE='23514';
 END IF;
 SELECT * INTO old FROM henvalt.performance_agreements WHERE shopify_connection_id=p_connection_id AND agreement_version=p_version;
 IF FOUND THEN
  IF old.terms_url IS DISTINCT FROM p_terms_url OR old.terms_sha256 IS DISTINCT FROM p_terms_sha256
     OR old.henvalt_percentage IS DISTINCT FROM a.henvalt_percentage OR old.currency IS DISTINCT FROM a.currency
     OR old.provider_subscription_id IS DISTINCT FROM a.provider_subscription_id OR old.usage_line_item_id IS DISTINCT FROM a.usage_line_item_id THEN
   RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_VERSION_IMMUTABLE' USING ERRCODE='23514';
  END IF;
  RETURN old.id;
 END IF;
 UPDATE henvalt.performance_agreements SET status='TERMINATED',terminated_at=clock_timestamp(),termination_reason='superseded_offer'
 WHERE shopify_connection_id=p_connection_id AND status='OFFERED';
 INSERT INTO henvalt.performance_agreements(tenant_id,shopify_connection_id,agreement_version,terms_url,terms_sha256,
 henvalt_percentage,currency,provider_subscription_id,usage_line_item_id,status)
 VALUES(v_tenant,p_connection_id,p_version,p_terms_url,p_terms_sha256,a.henvalt_percentage,a.currency,a.provider_subscription_id,a.usage_line_item_id,'OFFERED')
 RETURNING id INTO result_id;
 RETURN result_id;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.offer_performance_agreement(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.offer_performance_agreement(uuid,text,text,text) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.merchant_performance_agreement(p_connection_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; v_offer jsonb; v_accepted jsonb; v_account text; v_owner boolean;
BEGIN
 v_tenant:=henvalt.lock_performance_agreement_workspace(p_connection_id,false);
 SELECT status INTO v_account FROM henvalt.billing_accounts WHERE tenant_id=v_tenant;
 SELECT role::text='OWNER' INTO v_owner FROM henvalt.tenant_memberships WHERE tenant_id=v_tenant AND user_id=auth.uid();
 SELECT jsonb_build_object('id',id,'version',agreement_version,'termsUrl',terms_url,'termsSha256',terms_sha256,
 'percentage',henvalt_percentage,'currency',currency,'status',status) INTO v_offer
 FROM henvalt.performance_agreements WHERE tenant_id=v_tenant AND shopify_connection_id=p_connection_id AND status='OFFERED';
 SELECT jsonb_build_object('id',pa.id,'version',pa.agreement_version,'termsUrl',pa.terms_url,'termsSha256',pa.terms_sha256,
 'percentage',pa.henvalt_percentage,'currency',pa.currency,'status',pa.status,'acceptedAt',pa.accepted_at,'effectiveAt',pa.effective_at,
 'billingEligible',EXISTS(SELECT 1 FROM henvalt.billing_accounts ba WHERE ba.tenant_id=pa.tenant_id AND ba.status='ACTIVE'
   AND ba.provider='SHOPIFY' AND ba.test_mode IS FALSE AND ba.activated_at IS NOT NULL AND ba.cancelled_at IS NULL
   AND ba.provider_subscription_id=pa.provider_subscription_id AND ba.usage_line_item_id=pa.usage_line_item_id
   AND ba.henvalt_percentage=pa.henvalt_percentage AND ba.currency=pa.currency))
 INTO v_accepted FROM henvalt.performance_agreements pa
 WHERE pa.tenant_id=v_tenant AND pa.shopify_connection_id=p_connection_id AND pa.status='ACCEPTED';
 RETURN jsonb_build_object('connectionId',p_connection_id,'accountStatus',v_account,'canAccept',coalesce(v_owner,false),'offer',v_offer,'accepted',v_accepted);
END;
$fn$;

CREATE OR REPLACE FUNCTION henvalt.accept_performance_agreement(p_connection_id uuid,p_agreement_id uuid,p_version text,p_terms_sha256 text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; v_offer henvalt.performance_agreements%ROWTYPE; a henvalt.billing_accounts%ROWTYPE; v_now timestamptz;
BEGIN
 v_tenant:=henvalt.lock_performance_agreement_workspace(p_connection_id,true);
 SELECT * INTO a FROM henvalt.billing_accounts WHERE tenant_id=v_tenant AND provider='SHOPIFY' AND status='ACTIVE'
  AND test_mode IS FALSE AND activated_at IS NOT NULL AND cancelled_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_ACTIVE_BILLING_REQUIRED' USING ERRCODE='23514'; END IF;
 SELECT * INTO v_offer FROM henvalt.performance_agreements WHERE id=p_agreement_id AND tenant_id=v_tenant
  AND shopify_connection_id=p_connection_id FOR UPDATE;
 IF NOT FOUND OR v_offer.status NOT IN ('OFFERED','ACCEPTED') OR v_offer.agreement_version IS DISTINCT FROM p_version
   OR v_offer.terms_sha256 IS DISTINCT FROM p_terms_sha256 OR v_offer.provider_subscription_id IS DISTINCT FROM a.provider_subscription_id
   OR v_offer.usage_line_item_id IS DISTINCT FROM a.usage_line_item_id OR v_offer.currency IS DISTINCT FROM a.currency
   OR v_offer.henvalt_percentage IS DISTINCT FROM a.henvalt_percentage THEN
  RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_OFFER_STALE_OR_MISMATCHED' USING ERRCODE='23514';
 END IF;
 IF v_offer.status='ACCEPTED' THEN RETURN henvalt.merchant_performance_agreement(p_connection_id); END IF;
 v_now:=clock_timestamp();
 UPDATE henvalt.performance_agreements SET status='TERMINATED',terminated_at=v_now,termination_reason='superseded_by_accepted_version'
 WHERE tenant_id=v_tenant AND shopify_connection_id=p_connection_id AND status='ACCEPTED';
 UPDATE henvalt.performance_agreements SET status='ACCEPTED',accepted_by=auth.uid(),accepted_at=v_now,effective_at=v_now
 WHERE id=v_offer.id AND status='OFFERED';
 IF NOT FOUND THEN RAISE EXCEPTION 'PERFORMANCE_AGREEMENT_ACCEPTANCE_RACE' USING ERRCODE='40001'; END IF;
 INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload)
 VALUES(v_tenant,'PERFORMANCE_AGREEMENT_ACCEPTED','PERFORMANCE_AGREEMENT',v_offer.id,'MERCHANT',auth.uid()::text,
 jsonb_build_object('connectionId',p_connection_id,'version',p_version,'termsSha256',p_terms_sha256,'acceptedAt',v_now));
 RETURN henvalt.merchant_performance_agreement(p_connection_id);
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.merchant_performance_agreement(uuid),henvalt.accept_performance_agreement(uuid,uuid,text,text)
 FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION henvalt.merchant_performance_agreement(uuid),henvalt.accept_performance_agreement(uuid,uuid,text,text) TO authenticated;

-- A disconnect permanently ends the prior acceptance. A reconnect requires a
-- newly offered version and fresh acceptance; no historical ownership moves.
CREATE OR REPLACE FUNCTION henvalt.terminate_performance_agreements_on_disconnect()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
BEGIN
 IF OLD.active IS TRUE AND NEW.active IS NOT TRUE THEN
  UPDATE henvalt.performance_agreements SET status='TERMINATED',terminated_at=clock_timestamp(),termination_reason='shop_disconnected'
  WHERE shopify_connection_id=OLD.id AND tenant_id=OLD.tenant_id AND status IN ('OFFERED','ACCEPTED');
 END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.terminate_performance_agreements_on_disconnect() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS terminate_performance_agreements_on_disconnect ON henvalt.shopify_connections;
CREATE TRIGGER terminate_performance_agreements_on_disconnect AFTER UPDATE OF active ON henvalt.shopify_connections
 FOR EACH ROW EXECUTE FUNCTION henvalt.terminate_performance_agreements_on_disconnect();

-- Cancellation, subscription replacement or a rate/currency change invalidates
-- earlier acceptance. Preserve history and require fresh explicit acceptance.
CREATE OR REPLACE FUNCTION henvalt.terminate_performance_agreements_on_billing_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
BEGIN
 IF (OLD.status='ACTIVE' AND NEW.status<>'ACTIVE') OR (OLD.cancelled_at IS NULL AND NEW.cancelled_at IS NOT NULL)
    OR NEW.provider_subscription_id IS DISTINCT FROM OLD.provider_subscription_id
    OR NEW.usage_line_item_id IS DISTINCT FROM OLD.usage_line_item_id
    OR NEW.henvalt_percentage IS DISTINCT FROM OLD.henvalt_percentage OR NEW.currency IS DISTINCT FROM OLD.currency
    OR NEW.test_mode IS DISTINCT FROM OLD.test_mode THEN
  UPDATE henvalt.performance_agreements SET status='TERMINATED',terminated_at=clock_timestamp(),termination_reason='billing_account_changed'
   WHERE tenant_id=OLD.tenant_id AND status IN ('OFFERED','ACCEPTED');
 END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.terminate_performance_agreements_on_billing_change() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS terminate_performance_agreements_on_billing_change ON henvalt.billing_accounts;
CREATE TRIGGER terminate_performance_agreements_on_billing_change AFTER UPDATE OF status,cancelled_at,provider_subscription_id,usage_line_item_id,henvalt_percentage,currency,test_mode
 ON henvalt.billing_accounts FOR EACH ROW EXECUTE FUNCTION henvalt.terminate_performance_agreements_on_billing_change();

-- One authoritative eligibility predicate shared by measurement and charge
-- boundaries. Existing ledger billability remains an attribution fact, not an
-- assertion of commercial assent. Old rows are deliberately not backfilled.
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

CREATE OR REPLACE FUNCTION henvalt.measure_billing_entry(p_ledger_entry_id uuid,p_henvalt_percentage numeric)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE
 rl henvalt.revenue_ledger%ROWTYPE; bm henvalt.billing_measurements%ROWTYPE;
 pa henvalt.performance_agreements%ROWTYPE; a_id uuid; v_percentage numeric; v_period uuid; v_measurement uuid;
 v_period_start timestamptz; v_tenant uuid; v_connection uuid;
BEGIN
 SELECT tenant_id,shopify_connection_id INTO v_tenant,v_connection FROM henvalt.revenue_ledger WHERE id=p_ledger_entry_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Ledger entry not found'; END IF;
 IF v_connection IS NULL THEN RETURN NULL; END IF;
 -- Align with existing claim lock ordering; NOWAIT makes inverted legacy
 -- adjustment callers retry rather than deadlock with a concurrent claim.
 PERFORM 1 FROM henvalt.shopify_connections WHERE id=v_connection AND tenant_id=v_tenant FOR UPDATE NOWAIT;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM 1 FROM henvalt.tenants WHERE id=v_tenant FOR UPDATE NOWAIT;
 PERFORM 1 FROM henvalt.billing_accounts WHERE tenant_id=v_tenant FOR UPDATE NOWAIT;
 SELECT * INTO rl FROM henvalt.revenue_ledger WHERE id=p_ledger_entry_id FOR UPDATE;
 IF NOT FOUND OR rl.tenant_id IS DISTINCT FROM v_tenant OR rl.shopify_connection_id IS DISTINCT FROM v_connection
    OR rl.billable IS NOT TRUE OR rl.attribution_confidence<>'CONFIRMED' OR rl.amount IS NULL
    OR rl.amount=0 OR rl.amount::text IN ('NaN','Infinity','-Infinity') THEN RETURN NULL; END IF;
 SELECT * INTO bm FROM henvalt.billing_measurements WHERE tenant_id=v_tenant AND ledger_entry_id=rl.id FOR UPDATE;
 IF FOUND THEN
  IF bm.shopify_connection_id IS DISTINCT FROM v_connection OR bm.performance_agreement_id IS NULL THEN RETURN NULL; END IF;
  RETURN bm.id;
 END IF;
 IF rl.entry_type='RECOVERY' THEN
  a_id:=henvalt.eligible_performance_agreement(rl.id);
  IF a_id IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO pa FROM henvalt.performance_agreements WHERE id=a_id FOR SHARE;
  IF NOT FOUND OR henvalt.eligible_performance_agreement(rl.id) IS DISTINCT FROM a_id THEN RETURN NULL; END IF;
  v_percentage:=pa.henvalt_percentage;
 ELSIF rl.entry_type='ADJUSTMENT' AND rl.amount<0 THEN
  -- Refunds use the original measured rate even after termination. Unscoped
  -- historical fees remain for reconciliation, not cross-store offsets.
  SELECT original.performance_agreement_id,original.henvalt_percentage INTO a_id,v_percentage
  FROM henvalt.revenue_ledger prior JOIN henvalt.billing_measurements original ON original.ledger_entry_id=prior.id
   AND original.tenant_id=prior.tenant_id AND original.shopify_connection_id=prior.shopify_connection_id
  WHERE prior.tenant_id=v_tenant AND prior.shopify_connection_id=v_connection AND prior.order_id=rl.order_id
   AND prior.entry_type='RECOVERY' AND prior.attribution_id=rl.attribution_id AND original.henvalt_fee>0
   AND original.currency=rl.currency AND original.performance_agreement_id IS NOT NULL;
  IF NOT FOUND OR rl.shopify_connection_id IS DISTINCT FROM henvalt.reporting_ledger_connection(rl.tenant_id,rl.order_id,rl.opportunity_id,rl.recovery_id,rl.attribution_id) THEN RETURN NULL; END IF;
 ELSE RETURN NULL; END IF;
 IF p_henvalt_percentage IS NOT NULL AND p_henvalt_percentage IS DISTINCT FROM v_percentage THEN RETURN NULL; END IF;
 v_period_start:=date_trunc('month',rl.created_at);
 v_period:=henvalt.get_or_create_billing_period(v_tenant,v_period_start,v_period_start+interval '1 month');
 INSERT INTO henvalt.billing_measurements(tenant_id,shopify_connection_id,performance_agreement_id,billing_period_id,ledger_entry_id,
  recovered_revenue,henvalt_percentage,henvalt_fee,currency,status)
 VALUES(v_tenant,v_connection,a_id,v_period,rl.id,rl.amount,v_percentage,round(rl.amount*v_percentage/100,2),rl.currency,'MEASURED')
 ON CONFLICT(tenant_id,ledger_entry_id) WHERE ledger_entry_id IS NOT NULL DO NOTHING RETURNING id INTO v_measurement;
 IF v_measurement IS NULL THEN
  SELECT id INTO v_measurement FROM henvalt.billing_measurements WHERE tenant_id=v_tenant AND ledger_entry_id=rl.id
   AND shopify_connection_id=v_connection AND performance_agreement_id=a_id;
 END IF;
 IF v_measurement IS NOT NULL THEN UPDATE henvalt.revenue_ledger SET billing_status='MEASURED' WHERE id=rl.id AND billing_status='PENDING'; END IF;
 RETURN v_measurement;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.measure_billing_entry(uuid,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.measure_billing_entry(uuid,numeric) TO service_role;

CREATE OR REPLACE FUNCTION henvalt.post_recovery_to_ledger_and_measure_billing(p_attribution_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE v_ledger uuid; v_measurement uuid; v_tenant uuid; v_connection uuid; v_percentage numeric;
BEGIN
 SELECT tenant_id,shopify_connection_id INTO v_tenant,v_connection FROM henvalt.order_attributions WHERE id=p_attribution_id;
 IF v_connection IS NOT NULL THEN
  PERFORM 1 FROM henvalt.shopify_connections WHERE id=v_connection AND tenant_id=v_tenant FOR UPDATE NOWAIT;
  PERFORM 1 FROM henvalt.tenants WHERE id=v_tenant FOR UPDATE NOWAIT;
  PERFORM 1 FROM henvalt.billing_accounts WHERE tenant_id=v_tenant FOR UPDATE NOWAIT;
 END IF;
 v_ledger:=henvalt.post_recovery_to_ledger(p_attribution_id);
 IF v_ledger IS NULL THEN RETURN jsonb_build_object('ledger_entry_id',NULL,'billing_measured',false,'reason','NO_BILLABLE_LEDGER_ENTRY'); END IF;
 v_measurement:=henvalt.measure_billing_entry(v_ledger,NULL);
 IF v_measurement IS NULL THEN RETURN jsonb_build_object('ledger_entry_id',v_ledger,'billing_measured',false,'billing_pending',true,
  'reason','PERFORMANCE_AGREEMENT_OR_BILLING_ELIGIBILITY_REQUIRED'); END IF;
 SELECT henvalt_percentage INTO v_percentage FROM henvalt.billing_measurements WHERE id=v_measurement;
 RETURN jsonb_build_object('ledger_entry_id',v_ledger,'billing_measured',true,'billing_measurement_id',v_measurement,'henvalt_percentage',v_percentage);
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.post_recovery_to_ledger_and_measure_billing(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.post_recovery_to_ledger_and_measure_billing(uuid) TO service_role;

-- Prevent direct financial writes from circumventing the controlled measurement
-- function. Historical rows retain their original values; status-only
-- reconciliation updates do not rewrite the commercial reservation.
CREATE OR REPLACE FUNCTION henvalt.validate_performance_fee_reservation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE rl henvalt.revenue_ledger%ROWTYPE; pa henvalt.performance_agreements%ROWTYPE; v_expected uuid;
BEGIN
 IF TG_OP='UPDATE' THEN
  IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id OR NEW.ledger_entry_id IS DISTINCT FROM OLD.ledger_entry_id
   OR NEW.shopify_connection_id IS DISTINCT FROM OLD.shopify_connection_id OR NEW.performance_agreement_id IS DISTINCT FROM OLD.performance_agreement_id
   OR NEW.billing_period_id IS DISTINCT FROM OLD.billing_period_id OR NEW.created_at IS DISTINCT FROM OLD.created_at
   OR NEW.recovered_revenue IS DISTINCT FROM OLD.recovered_revenue OR NEW.henvalt_percentage IS DISTINCT FROM OLD.henvalt_percentage
   OR NEW.henvalt_fee IS DISTINCT FROM OLD.henvalt_fee OR NEW.currency IS DISTINCT FROM OLD.currency THEN
    RAISE EXCEPTION 'PERFORMANCE_FEE_RESERVATION_IMMUTABLE' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
 END IF;
 SELECT * INTO rl FROM henvalt.revenue_ledger WHERE id=NEW.ledger_entry_id AND tenant_id=NEW.tenant_id;
 IF NOT FOUND OR NEW.shopify_connection_id IS NULL OR NEW.shopify_connection_id IS DISTINCT FROM rl.shopify_connection_id
  OR NEW.performance_agreement_id IS NULL OR NEW.recovered_revenue IS DISTINCT FROM rl.amount OR NEW.currency IS DISTINCT FROM rl.currency
  OR NEW.status<>'MEASURED' THEN RAISE EXCEPTION 'PERFORMANCE_FEE_RESERVATION_SCOPE_REQUIRED' USING ERRCODE='23514'; END IF;
 PERFORM 1 FROM henvalt.shopify_connections WHERE id=rl.shopify_connection_id AND tenant_id=rl.tenant_id FOR SHARE NOWAIT;
 PERFORM 1 FROM henvalt.billing_accounts WHERE tenant_id=rl.tenant_id FOR SHARE NOWAIT;
 SELECT * INTO pa FROM henvalt.performance_agreements WHERE id=NEW.performance_agreement_id AND tenant_id=rl.tenant_id
  AND shopify_connection_id=rl.shopify_connection_id FOR SHARE;
 IF NOT FOUND OR pa.currency IS DISTINCT FROM NEW.currency OR pa.henvalt_percentage IS DISTINCT FROM NEW.henvalt_percentage
    OR NEW.henvalt_fee IS DISTINCT FROM round(NEW.recovered_revenue*NEW.henvalt_percentage/100,2) THEN
  RAISE EXCEPTION 'PERFORMANCE_FEE_RESERVATION_TERMS_MISMATCH' USING ERRCODE='23514'; END IF;
 IF rl.entry_type='RECOVERY' THEN
  v_expected:=henvalt.eligible_performance_agreement(rl.id);
  IF v_expected IS DISTINCT FROM pa.id THEN RAISE EXCEPTION 'PERFORMANCE_FEE_RESERVATION_NOT_AUTHORIZED' USING ERRCODE='23514'; END IF;
 ELSIF rl.entry_type='ADJUSTMENT' AND rl.amount<0 THEN
  IF NOT EXISTS(SELECT 1 FROM henvalt.revenue_ledger prior JOIN henvalt.billing_measurements original
    ON original.ledger_entry_id=prior.id AND original.tenant_id=prior.tenant_id
    WHERE prior.tenant_id=rl.tenant_id AND prior.shopify_connection_id=rl.shopify_connection_id
      AND prior.order_id=rl.order_id AND prior.attribution_id=rl.attribution_id AND prior.entry_type='RECOVERY'
      AND original.shopify_connection_id=rl.shopify_connection_id AND original.performance_agreement_id=pa.id
      AND original.henvalt_percentage=NEW.henvalt_percentage AND original.henvalt_fee>0 AND original.currency=NEW.currency)
   OR rl.shopify_connection_id IS DISTINCT FROM henvalt.reporting_ledger_connection(rl.tenant_id,rl.order_id,rl.opportunity_id,rl.recovery_id,rl.attribution_id)
  THEN RAISE EXCEPTION 'PERFORMANCE_FEE_CREDIT_ORIGIN_REQUIRED' USING ERRCODE='23514'; END IF;
 ELSE RAISE EXCEPTION 'PERFORMANCE_FEE_RESERVATION_TYPE_INVALID' USING ERRCODE='23514'; END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.validate_performance_fee_reservation() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS validate_performance_fee_reservation ON henvalt.billing_measurements;
CREATE TRIGGER validate_performance_fee_reservation BEFORE INSERT OR UPDATE OF tenant_id,ledger_entry_id,shopify_connection_id,performance_agreement_id,billing_period_id,created_at,recovered_revenue,henvalt_percentage,henvalt_fee,currency
 ON henvalt.billing_measurements FOR EACH ROW EXECUTE FUNCTION henvalt.validate_performance_fee_reservation();
REVOKE INSERT,UPDATE,DELETE,TRUNCATE ON henvalt.billing_measurements FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION henvalt.control_plane_claim_billing_usage(p_shop_domain text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_shop text := lower(btrim(coalesce(p_shop_domain, '')));
  v_tenant_id uuid;
  v_line_item text;
  v_currency char(3);
  v_test_mode boolean;
  v_active_shop_count integer;
  v_charge henvalt.billing_usage_charges%ROWTYPE;
  v_measurement henvalt.billing_measurements%ROWTYPE;
  v_credit record;
  v_remaining numeric(18,4);
  v_credit_remaining numeric(18,4);
  v_apply numeric(18,4);
BEGIN
  IF v_shop !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com'
     OR v_shop <> (split_part(v_shop,'.',1) || '.myshopify.com') THEN
    RAISE EXCEPTION 'Invalid Shopify shop domain' USING ERRCODE = '22023';
  END IF;

  SELECT sc.tenant_id
    INTO v_tenant_id
    FROM henvalt.shopify_connections sc
    JOIN henvalt.tenants t ON t.id = sc.tenant_id
   WHERE lower(sc.shop_domain) = v_shop
     AND sc.active = true
     AND sc.reauth_required_at IS NULL
     AND t.status = 'ACTIVE'
   LIMIT 1
   FOR UPDATE OF sc;

  IF v_tenant_id IS NULL THEN
    RETURN jsonb_build_object('available', false, 'reason', 'SHOP_NOT_ACTIVE');
  END IF;

  -- Lock the tenant row before counting active shops. A concurrent insert into
  -- shopify_connections must take a foreign-key KEY SHARE lock on this tenant,
  -- so it cannot create a second active shop between this check and the claim.
  PERFORM 1
    FROM henvalt.tenants
   WHERE id = v_tenant_id
     AND status = 'ACTIVE'
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('available', false, 'reason', 'SHOP_NOT_ACTIVE');
  END IF;

  -- Billing accounts are tenant-scoped. Until billing is explicitly bound to a
  -- single shop, never let one tenant's subscription be selected by two shops.
  SELECT count(*) INTO v_active_shop_count
    FROM henvalt.shopify_connections
   WHERE tenant_id = v_tenant_id
     AND active = true;

  IF v_active_shop_count <> 1 THEN
    RETURN jsonb_build_object('available', false, 'reason', 'SINGLE_ACTIVE_SHOP_REQUIRED');
  END IF;

  -- Serialize claim against subscription cancellation/suspension updates.
  -- The account row is locked before any charge/measurement mutation; after a
  -- waiting cancellation commits, this SELECT rechecks status and returns no row.
  SELECT usage_line_item_id, currency, test_mode
    INTO v_line_item, v_currency, v_test_mode
    FROM henvalt.billing_accounts
   WHERE tenant_id = v_tenant_id
     AND status = 'ACTIVE'
   FOR UPDATE;

  IF v_line_item IS NULL THEN
    RETURN jsonb_build_object('available', false, 'reason', 'BILLING_SUBSCRIPTION_NOT_ACTIVE');
  END IF;

  -- This candidate worker is deliberately locked to Shopify test subscriptions.
  -- Live merchant charges require a separate reviewed migration and cutover.
  IF v_test_mode IS DISTINCT FROM TRUE THEN
    RETURN jsonb_build_object('available', false, 'reason', 'TEST_MODE_REQUIRED');
  END IF;

  -- Recover exhausted charges whose previous escalation RPC could not persist
  -- after a provider timeout. The next scheduler tick retries this durable
  -- state transition before considering any new charge.
  WITH repaired AS (
    UPDATE henvalt.billing_usage_charges buc
       SET reconciliation_status = 'REQUIRED',
           reconciliation_required_at = COALESCE(reconciliation_required_at, now()),
           reconciliation_reason = 'BILLING_RETRY_BUDGET_EXHAUSTED',
           reconciliation_evidence = jsonb_build_object(
             'source', 'billing_claim_repair',
             'attemptCount', buc.attempt_count,
             'recordedAt', now()
           ),
           updated_at = now()
     WHERE buc.tenant_id = v_tenant_id
       AND buc.provider = 'SHOPIFY'
       AND buc.status IN ('PENDING','FAILED')
       AND buc.provider_usage_record_id IS NULL
       AND buc.attempt_count >= 5
       AND buc.reconciliation_status = 'NONE'
    RETURNING buc.id, buc.tenant_id, buc.attempt_count
  )
  INSERT INTO henvalt.audit_log(
    tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload
  )
  SELECT
    repaired.tenant_id,'BILLING_RECONCILIATION_REQUIRED','BILLING_USAGE_CHARGE',
    repaired.id,'SYSTEM','henvalt-shopify-usage-billing-repair',
    jsonb_build_object(
      'reason','BILLING_RETRY_BUDGET_EXHAUSTED',
      'attemptCount',repaired.attempt_count,
      'shop',v_shop
    )
  FROM repaired;

  -- Lock one positive, confirmed, measured recovery. A pre-existing charge is
  -- retried with its original net amount; credits are never reallocated on retry.
  SELECT bm.*
    INTO v_measurement
    FROM henvalt.billing_measurements bm
    JOIN henvalt.revenue_ledger rl
      ON rl.id = bm.ledger_entry_id
     AND rl.tenant_id = bm.tenant_id
    LEFT JOIN henvalt.billing_usage_charges buc
      ON buc.billing_measurement_id = bm.id
   WHERE bm.tenant_id = v_tenant_id
     AND bm.status = 'MEASURED'
     AND bm.henvalt_fee > 0
     AND bm.performance_agreement_id=henvalt.eligible_performance_agreement(bm.ledger_entry_id)
     AND bm.shopify_connection_id=rl.shopify_connection_id
     AND EXISTS(SELECT 1 FROM henvalt.shopify_connections sc WHERE sc.id=bm.shopify_connection_id AND sc.tenant_id=v_tenant_id AND lower(sc.shop_domain)=v_shop AND sc.active)
     AND bm.currency = v_currency
     AND rl.entry_type = 'RECOVERY'
     AND rl.billable = true
     AND rl.attribution_confidence = 'CONFIRMED'
     AND rl.billing_status = 'MEASURED'
     AND (buc.id IS NULL OR buc.reconciliation_status IN ('NONE','NOT_FOUND_CONFIRMED'))
     AND (
       buc.id IS NULL
       OR (buc.status = 'FAILED' AND buc.attempt_count < 5 AND buc.attempted_at < now() - interval '1 minute')
       OR (buc.status = 'PENDING' AND buc.attempt_count < 5 AND buc.attempted_at < now() - interval '2 minutes')
     )
   ORDER BY bm.created_at, bm.id
   LIMIT 1
   FOR UPDATE OF bm SKIP LOCKED;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('available', false, 'reason', 'NO_PENDING_USAGE_CHARGE');
  END IF;

  SELECT *
    INTO v_charge
    FROM henvalt.billing_usage_charges
   WHERE billing_measurement_id = v_measurement.id
   LIMIT 1
   FOR UPDATE;

  IF FOUND THEN
    UPDATE henvalt.billing_usage_charges
       SET status = 'PENDING',
           reconciliation_status = 'NONE',
           reconciliation_required_at = NULL,
           reconciliation_reason = NULL,
           reconciliation_evidence = '{}'::jsonb,
           reconciliation_resolved_at = NULL,
           reconciliation_operator_reference = NULL,
           reconciliation_operator_note = NULL,
           attempt_count = attempt_count + 1,
           attempted_at = now(),
           error_code = NULL,
           error_message = NULL,
           updated_at = now()
     WHERE id = v_charge.id
     RETURNING * INTO v_charge;

    RETURN jsonb_build_object(
      'available', true,
      'chargeId', v_charge.id,
      'measurementId', v_measurement.id,
      'tenantId', v_tenant_id,
      'shop', v_shop,
      'testMode', v_test_mode,
      'subscriptionLineItemId', v_line_item,
      'amount', v_charge.amount,
      'currency', v_charge.currency,
      'idempotencyKey', v_charge.idempotency_key,
      'attempt', v_charge.attempt_count
    );
  END IF;

  v_remaining := v_measurement.henvalt_fee;

  -- Allocate each eligible refund/cancellation credit once. Row locks serialize
  -- competing workers so the same credit cannot reduce two charges.
  FOR v_credit IN
    SELECT cbm.id
      FROM henvalt.billing_measurements cbm
      JOIN henvalt.revenue_ledger crl
        ON crl.id = cbm.ledger_entry_id
       AND crl.tenant_id = cbm.tenant_id
     WHERE cbm.tenant_id = v_tenant_id
       AND cbm.currency = v_currency
       AND cbm.status = 'MEASURED'
       AND cbm.henvalt_fee < 0
       AND cbm.shopify_connection_id=v_measurement.shopify_connection_id
       AND crl.shopify_connection_id=v_measurement.shopify_connection_id
       AND cbm.performance_agreement_id IS NOT NULL
       AND crl.entry_type = 'ADJUSTMENT'
       AND crl.billable = true
       AND crl.attribution_confidence = 'CONFIRMED'
       AND crl.billing_status = 'MEASURED'
     ORDER BY cbm.created_at, cbm.id
     FOR UPDATE OF cbm
  LOOP
    EXIT WHEN v_remaining <= 0;

    -- Re-read the offset total in a fresh READ COMMITTED statement snapshot
    -- after obtaining the credit-row lock. The cursor snapshot may predate a
    -- competing worker's commit while this loop waited for that lock.
    SELECT abs(cbm.henvalt_fee) - COALESCE(sum(o.amount), 0)
      INTO v_credit_remaining
      FROM henvalt.billing_measurements cbm
      LEFT JOIN henvalt.billing_measurement_credit_offsets o
        ON o.tenant_id = cbm.tenant_id
       AND o.credit_measurement_id = cbm.id
     WHERE cbm.id = v_credit.id
       AND cbm.tenant_id = v_tenant_id
     GROUP BY cbm.henvalt_fee;

    IF COALESCE(v_credit_remaining, 0) <= 0 THEN
      CONTINUE;
    END IF;

    v_apply := LEAST(v_remaining, v_credit_remaining);

    INSERT INTO henvalt.billing_measurement_credit_offsets (
      tenant_id, credit_measurement_id, charge_measurement_id, amount
    ) VALUES (
      v_tenant_id, v_credit.id, v_measurement.id, v_apply
    )
    ON CONFLICT (tenant_id, credit_measurement_id, charge_measurement_id)
    DO NOTHING;

    IF FOUND THEN
      v_remaining := v_remaining - v_apply;
    END IF;
  END LOOP;

  IF v_remaining <= 0 THEN
    UPDATE henvalt.billing_measurements
       SET status = 'VOIDED'
     WHERE id = v_measurement.id
       AND tenant_id = v_tenant_id
       AND status = 'MEASURED';

    UPDATE henvalt.revenue_ledger
       SET billing_status = 'VOIDED'
     WHERE id = v_measurement.ledger_entry_id
       AND tenant_id = v_tenant_id
       AND billing_status = 'MEASURED';

    RETURN jsonb_build_object(
      'available', false,
      'reason', 'FULLY_OFFSET_BY_REFUND_CREDIT',
      'measurementId', v_measurement.id,
      'creditApplied', v_measurement.henvalt_fee
    );
  END IF;

  INSERT INTO henvalt.billing_usage_charges (
    tenant_id, billing_measurement_id, provider, idempotency_key,
    amount, currency, status, attempt_count, attempted_at
  ) VALUES (
    v_tenant_id,
    v_measurement.id,
    'SHOPIFY',
    'henvalt-recovery-' || replace(v_measurement.id::text, '-', ''),
    v_remaining,
    v_measurement.currency,
    'PENDING',
    1,
    now()
  )
  RETURNING * INTO v_charge;

  RETURN jsonb_build_object(
    'available', true,
    'chargeId', v_charge.id,
    'measurementId', v_measurement.id,
    'tenantId', v_tenant_id,
    'shop', v_shop,
    'testMode', v_test_mode,
    'subscriptionLineItemId', v_line_item,
    'amount', v_charge.amount,
    'currency', v_charge.currency,
    'idempotencyKey', v_charge.idempotency_key,
    'attempt', v_charge.attempt_count,
    'grossFee', v_measurement.henvalt_fee,
    'refundCreditApplied', v_measurement.henvalt_fee - v_remaining
  );
END;
$function$;
CREATE OR REPLACE FUNCTION henvalt.control_plane_authorize_billing_usage_egress(
  p_shop_domain text,
  p_charge_id uuid,
  p_idempotency_key text,
  p_subscription_line_item_id text,
  p_amount numeric,
  p_currency text,
  p_attempt integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_shop text := lower(btrim(coalesce(p_shop_domain, '')));
  v_tenant_id uuid;
  v_line_item text;
  v_test_mode boolean;
  v_active_shop_count integer;
  v_charge henvalt.billing_usage_charges%ROWTYPE;
  v_authorized_at timestamptz;
BEGIN
  IF v_shop !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com'
     OR v_shop <> (split_part(v_shop,'.',1) || '.myshopify.com')
     OR p_charge_id IS NULL
     OR length(coalesce(p_idempotency_key,'')) NOT BETWEEN 1 AND 255
     OR length(coalesce(p_subscription_line_item_id,'')) NOT BETWEEN 1 AND 255
     OR p_amount IS NULL OR p_amount <= 0
     OR coalesce(p_currency,'') !~ '^[A-Z]{3}$'
     OR p_attempt IS NULL OR p_attempt < 1 OR p_attempt > 5 THEN
    RAISE EXCEPTION 'Invalid billing egress authorization envelope' USING ERRCODE = '22023';
  END IF;

  -- Match the claim path's lock order: shop -> tenant -> billing account -> charge.
  -- A cancellation committed before this check is therefore observed here.
  SELECT sc.tenant_id
    INTO v_tenant_id
    FROM henvalt.shopify_connections sc
   WHERE lower(sc.shop_domain) = v_shop
     AND sc.active IS TRUE
     AND sc.reauth_required_at IS NULL
   LIMIT 1
   FOR UPDATE OF sc;

  IF v_tenant_id IS NULL THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'SHOP_NOT_ACTIVE');
  END IF;

  PERFORM 1
    FROM henvalt.tenants t
   WHERE t.id = v_tenant_id
     AND t.status = 'ACTIVE'
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'TENANT_NOT_ACTIVE');
  END IF;

  SELECT count(*)
    INTO v_active_shop_count
    FROM henvalt.shopify_connections sc
   WHERE sc.tenant_id = v_tenant_id
     AND sc.active IS TRUE;

  IF v_active_shop_count <> 1 THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'SINGLE_ACTIVE_SHOP_REQUIRED');
  END IF;

  SELECT ba.usage_line_item_id, ba.test_mode
    INTO v_line_item, v_test_mode
    FROM henvalt.billing_accounts ba
   WHERE ba.tenant_id = v_tenant_id
     AND ba.provider = 'SHOPIFY'
     AND ba.status = 'ACTIVE'
   FOR UPDATE;

  IF v_line_item IS NULL THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'BILLING_SUBSCRIPTION_NOT_ACTIVE');
  END IF;

  IF v_test_mode IS DISTINCT FROM TRUE THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'TEST_MODE_REQUIRED');
  END IF;

  IF v_line_item IS DISTINCT FROM p_subscription_line_item_id THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'SUBSCRIPTION_LINE_ITEM_CHANGED');
  END IF;

  SELECT buc.*
    INTO v_charge
    FROM henvalt.billing_usage_charges buc
   WHERE buc.id = p_charge_id
     AND buc.tenant_id = v_tenant_id
     AND buc.provider = 'SHOPIFY'
     AND buc.status = 'PENDING'
     AND buc.idempotency_key = p_idempotency_key
     AND buc.amount = p_amount
     AND buc.currency::text = p_currency
     AND buc.attempt_count = p_attempt
   FOR UPDATE;

  IF v_charge.id IS NULL THEN
    RETURN jsonb_build_object('authorized', false, 'reason', 'CHARGE_CLAIM_STALE');
  END IF;

  IF NOT EXISTS(SELECT 1 FROM henvalt.billing_measurements bm JOIN henvalt.shopify_connections sc ON sc.id=bm.shopify_connection_id AND sc.tenant_id=bm.tenant_id
    WHERE bm.id=v_charge.billing_measurement_id AND bm.tenant_id=v_tenant_id AND lower(sc.shop_domain)=v_shop
     AND bm.performance_agreement_id=henvalt.eligible_performance_agreement(bm.ledger_entry_id)) THEN
    RETURN jsonb_build_object('authorized',false,'reason','PERFORMANCE_AGREEMENT_OR_CONNECTION_REQUIRED');
  END IF;

  -- Persist a one-time point-of-no-return for this exact attempt. A repeat
  -- authorization of the same attempt is idempotent; a later attempt must pass
  -- all active-subscription checks again and receives a fresh marker.
  IF v_charge.egress_authorized_attempt IS DISTINCT FROM p_attempt THEN
    v_authorized_at := clock_timestamp();

    UPDATE henvalt.billing_usage_charges
       SET egress_authorized_at = v_authorized_at,
           egress_authorized_attempt = p_attempt,
           updated_at = v_authorized_at
     WHERE id = v_charge.id
       AND tenant_id = v_tenant_id;

    INSERT INTO henvalt.audit_log(
      tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload
    ) VALUES (
      v_tenant_id,'BILLING_USAGE_EGRESS_AUTHORIZED','BILLING_USAGE_CHARGE',
      v_charge.id,'SYSTEM','henvalt-shopify-usage-billing',
      jsonb_build_object(
        'attempt',p_attempt,
        'idempotencyKey',p_idempotency_key,
        'amount',v_charge.amount,
        'currency',v_charge.currency::text,
        'authorizedAt',v_authorized_at
      )
    );
  ELSE
    v_authorized_at := v_charge.egress_authorized_at;
  END IF;

  RETURN jsonb_build_object(
    'authorized', true,
    'chargeId', v_charge.id,
    'attempt', v_charge.attempt_count,
    'authorizedAt', v_authorized_at
  );
END;
$function$;
REVOKE ALL ON FUNCTION henvalt.control_plane_claim_billing_usage(text),henvalt.control_plane_authorize_billing_usage_egress(text,uuid,text,text,numeric,text,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.control_plane_claim_billing_usage(text),henvalt.control_plane_authorize_billing_usage_egress(text,uuid,text,text,numeric,text,integer) TO service_role;
COMMIT;
