-- Bind the existing replay object guard to the immutable receipt connection.
-- The lease/tenant and lifecycle-marker functions retain their signatures.
-- Inactive or unscoped receipts cannot authorize business mutations; their
-- failure/processed markers retain the existing independent webhook guard.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.assert_shopify_replay_object_tenant(
 p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid,
 p_object_table text,p_object_id uuid
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE v_connection uuid; v_webhook uuid; v_matches boolean;
BEGIN
 PERFORM henvalt.assert_shopify_replay_tenant_for_write(p_job_id,p_worker_id,p_lease_id,p_tenant_id);
 -- A lease identifies a receipt, not a freely selectable shop. Hold the
 -- connection and tenant state through the caller's business mutation.
 SELECT w.shopify_connection_id,w.id INTO v_connection,v_webhook
 FROM henvalt.background_jobs j
 JOIN henvalt.webhook_events w ON w.id::text=j.payload->>'webhook_id' AND w.tenant_id=j.tenant_id
 JOIN henvalt.shopify_connections sc ON sc.id=w.shopify_connection_id AND sc.tenant_id=w.tenant_id
 JOIN henvalt.tenants t ON t.id=sc.tenant_id
 WHERE j.id=p_job_id AND j.tenant_id=p_tenant_id AND w.source='shopify'
   AND w.metadata->>'ingress_hmac_verified'='true'
   AND lower(w.metadata->>'shop_domain')=lower(sc.shop_domain)
   AND sc.active IS TRUE AND sc.reauth_required_at IS NULL AND t.status='ACTIVE'
 FOR SHARE OF sc,t,w;
 IF NOT FOUND OR v_connection IS NULL THEN
   RAISE EXCEPTION 'SHOPIFY_REPLAY_CONNECTION_NOT_AUTHORIZED' USING ERRCODE='42501';
 END IF;
 IF p_object_table IS NULL OR p_object_table NOT IN ('customers','checkouts','canonical_events','opportunities','orders','order_attributions','recovery_sequences','recovery_interventions') THEN
   RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_TABLE_NOT_ALLOWED' USING ERRCODE='22023';
 END IF;
 -- Nullable customer/checkout inputs retain their old semantics, but even
 -- these must pass the live receipt guard above.
 IF p_object_id IS NULL THEN RETURN; END IF;
 CASE p_object_table
  WHEN 'customers' THEN SELECT EXISTS(SELECT 1 FROM henvalt.customers x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'checkouts' THEN SELECT EXISTS(SELECT 1 FROM henvalt.checkouts x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'canonical_events' THEN SELECT EXISTS(SELECT 1 FROM henvalt.canonical_events x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection AND x.webhook_event_id=v_webhook AND x.source='shopify') INTO v_matches;
  WHEN 'opportunities' THEN SELECT EXISTS(SELECT 1 FROM henvalt.opportunities x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'orders' THEN SELECT EXISTS(SELECT 1 FROM henvalt.orders x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'order_attributions' THEN SELECT EXISTS(SELECT 1 FROM henvalt.order_attributions x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'recovery_sequences' THEN SELECT EXISTS(SELECT 1 FROM henvalt.recovery_sequences x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
  WHEN 'recovery_interventions' THEN SELECT EXISTS(SELECT 1 FROM henvalt.recovery_interventions x WHERE x.id=p_object_id AND x.tenant_id=p_tenant_id AND x.shopify_connection_id=v_connection) INTO v_matches;
 END CASE;
 IF v_matches IS NOT TRUE THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_CONNECTION_MISMATCH' USING ERRCODE='42501'; END IF;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid) TO service_role;
COMMIT;
