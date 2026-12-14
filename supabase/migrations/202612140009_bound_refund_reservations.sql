-- Preserve the existing refund/offset model. Cap cumulative credits against
-- the original connection-specific fee reservation, including after termination.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.refund_credit_within_original_reservation(p_ledger_id uuid,p_agreement_id uuid,p_fee numeric)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE rl henvalt.revenue_ledger%ROWTYPE; original henvalt.billing_measurements%ROWTYPE; v_revenue numeric; v_fee numeric;
BEGIN
 SELECT * INTO rl FROM henvalt.revenue_ledger WHERE id=p_ledger_id;
 IF NOT FOUND OR rl.entry_type<>'ADJUSTMENT' OR rl.amount>=0 OR rl.billable IS NOT TRUE OR rl.attribution_confidence<>'CONFIRMED'
   OR rl.shopify_connection_id IS NULL OR nullif(rl.metadata->>'source_event_id','') IS NULL
   OR p_agreement_id IS NULL OR p_fee IS NULL OR p_fee>0 OR p_fee::text IN ('NaN','Infinity','-Infinity') THEN RETURN false; END IF;
 SELECT bm.* INTO original FROM henvalt.billing_measurements bm JOIN henvalt.revenue_ledger prior ON prior.id=bm.ledger_entry_id AND prior.tenant_id=bm.tenant_id
 WHERE prior.tenant_id=rl.tenant_id AND prior.shopify_connection_id=rl.shopify_connection_id AND prior.order_id=rl.order_id
   AND prior.attribution_id=rl.attribution_id AND prior.entry_type='RECOVERY' AND prior.billable AND prior.attribution_confidence='CONFIRMED'
   AND bm.shopify_connection_id=rl.shopify_connection_id AND bm.performance_agreement_id=p_agreement_id AND bm.currency=rl.currency
   AND bm.recovered_revenue>0 AND bm.henvalt_fee>0
 FOR UPDATE OF bm NOWAIT;
 IF NOT FOUND THEN RETURN false; END IF;
 -- Count every existing credit regardless of settlement status. A voided or
 -- allocated credit is not reusable capacity. The origin-row lock serializes
 -- both the public measurement routine and direct reservation insertion.
 SELECT coalesce(sum(abs(bm.recovered_revenue)),0),coalesce(sum(abs(bm.henvalt_fee)),0) INTO v_revenue,v_fee
 FROM henvalt.billing_measurements bm JOIN henvalt.revenue_ledger adj ON adj.id=bm.ledger_entry_id AND adj.tenant_id=bm.tenant_id
 WHERE bm.tenant_id=rl.tenant_id AND bm.shopify_connection_id=rl.shopify_connection_id AND bm.performance_agreement_id=p_agreement_id
  AND bm.currency=rl.currency AND adj.shopify_connection_id=rl.shopify_connection_id AND adj.order_id=rl.order_id AND adj.attribution_id=rl.attribution_id
  AND adj.entry_type='ADJUSTMENT' AND bm.recovered_revenue<0 AND adj.id<>rl.id;
 RETURN v_revenue+abs(rl.amount)<=original.recovered_revenue AND v_fee+abs(p_fee)<=original.henvalt_fee;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.refund_credit_within_original_reservation(uuid,uuid,numeric) FROM PUBLIC,anon,authenticated,service_role;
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
 IF rl.entry_type='ADJUSTMENT' AND NOT henvalt.refund_credit_within_original_reservation(rl.id,a_id,round(rl.amount*v_percentage/100,2)) THEN RETURN NULL; END IF;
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
  IF NOT henvalt.refund_credit_within_original_reservation(rl.id,pa.id,NEW.henvalt_fee)
     OR NOT EXISTS(SELECT 1 FROM henvalt.revenue_ledger prior JOIN henvalt.billing_measurements original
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

-- Once a new commercial reservation exists, its ledger identity and value
-- must remain intact. Refunds append adjustments rather than rewriting it.
CREATE OR REPLACE FUNCTION henvalt.protect_reserved_ledger_identity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
BEGIN
 IF EXISTS(SELECT 1 FROM henvalt.billing_measurements bm WHERE bm.tenant_id=OLD.tenant_id AND bm.ledger_entry_id=OLD.id AND bm.performance_agreement_id IS NOT NULL) THEN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'RESERVED_LEDGER_IMMUTABLE' USING ERRCODE='23514'; END IF;
  IF (NEW.id,NEW.tenant_id,NEW.shopify_connection_id,NEW.order_id,NEW.opportunity_id,NEW.recovery_id,NEW.attribution_id,NEW.entry_type,NEW.amount,NEW.currency,NEW.attribution_confidence,NEW.billable,NEW.metadata->>'source_event_id')
    IS DISTINCT FROM (OLD.id,OLD.tenant_id,OLD.shopify_connection_id,OLD.order_id,OLD.opportunity_id,OLD.recovery_id,OLD.attribution_id,OLD.entry_type,OLD.amount,OLD.currency,OLD.attribution_confidence,OLD.billable,OLD.metadata->>'source_event_id') THEN
   RAISE EXCEPTION 'RESERVED_LEDGER_IMMUTABLE' USING ERRCODE='23514'; END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.protect_reserved_ledger_identity() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS protect_reserved_ledger_identity ON henvalt.revenue_ledger;
CREATE TRIGGER protect_reserved_ledger_identity BEFORE UPDATE OR DELETE ON henvalt.revenue_ledger FOR EACH ROW EXECUTE FUNCTION henvalt.protect_reserved_ledger_identity();
COMMIT;
