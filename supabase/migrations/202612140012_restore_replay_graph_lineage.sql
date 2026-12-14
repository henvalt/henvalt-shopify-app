-- Restore the existing graph guard (202611220008), extending it to the
-- captured connection at every edge. No historical records are reparented.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.assert_shopify_replay_object_graph_tenant(
 p_tenant_id uuid,p_object_table text,p_object_id uuid
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE root jsonb; parent jsonb; v_connection uuid; edge record;
BEGIN
 IF p_tenant_id IS NULL OR p_object_id IS NULL THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_ARGUMENTS_INVALID' USING ERRCODE='22023';
 END IF;
 IF p_object_table IS NULL OR p_object_table NOT IN ('customers','checkouts','canonical_events','opportunities','orders','order_attributions','recovery_sequences','recovery_interventions') THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_TABLE_NOT_ALLOWED' USING ERRCODE='22023';
 END IF;
 -- Identifiers are limited to the fixed allowlist. Share locks prevent a
 -- concurrent parent rewrite between this check and the guarded mutation.
 EXECUTE format('SELECT to_jsonb(x) FROM henvalt.%I x WHERE x.id=$1 AND x.tenant_id=$2 FOR SHARE',p_object_table)
 INTO root USING p_object_id,p_tenant_id;
 v_connection:=nullif(root->>'shopify_connection_id','')::uuid;
 IF root IS NULL OR v_connection IS NULL THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_ROOT_SCOPE_MISMATCH' USING ERRCODE='42501';
 END IF;
 IF p_object_table='recovery_sequences' AND root->>'opportunity_id' IS NULL THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_MISSING_OPPORTUNITY' USING ERRCODE='42501';
 END IF;
 IF p_object_table='canonical_events' AND (root->>'webhook_event_id' IS NULL OR root->>'source' IS DISTINCT FROM 'shopify') THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_MISSING_WEBHOOK' USING ERRCODE='42501';
 END IF;
 IF p_object_table='order_attributions' AND root->>'order_id' IS NULL THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_MISSING_ORDER' USING ERRCODE='42501';
 END IF;
 -- The graph is acyclic by table type; recurse into each referenced parent.
 FOR edge IN SELECT * FROM (VALUES
 ('checkouts','customers','customer_id'),
 ('canonical_events','webhook_events','webhook_event_id'),
 ('opportunities','customers','customer_id'),
 ('opportunities','checkouts','checkout_id'),
 ('opportunities','canonical_events','source_event_id'),
 ('orders','customers','customer_id'),
 ('orders','checkouts','checkout_id'),
 ('recovery_sequences','opportunities','opportunity_id'),
 ('recovery_interventions','recovery_sequences','sequence_id'),
 ('recovery_interventions','opportunities','opportunity_id'),
 ('order_attributions','orders','order_id'),
 ('order_attributions','recovery_sequences','recovery_id'),
 ('order_attributions','opportunities','opportunity_id'),
 ('order_attributions','recovery_interventions','matched_intervention_id')
 ) AS edges(child_table,parent_table,field_name)
 WHERE child_table=p_object_table AND root->>field_name IS NOT NULL
 LOOP
  EXECUTE format('SELECT to_jsonb(x) FROM henvalt.%I x WHERE x.id=$1 AND x.tenant_id=$2 AND x.shopify_connection_id=$3 FOR SHARE',edge.parent_table)
  INTO parent USING (root->>edge.field_name)::uuid,p_tenant_id,v_connection;
  IF parent IS NULL THEN
   RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_PARENT_SCOPE_MISMATCH' USING ERRCODE='42501';
  END IF;
  IF edge.parent_table='webhook_events' THEN
   IF parent->>'source' IS DISTINCT FROM 'shopify' OR parent#>>'{metadata,ingress_hmac_verified}' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_WEBHOOK_UNVERIFIED' USING ERRCODE='42501';
   END IF;
  ELSE
   PERFORM henvalt.assert_shopify_replay_object_graph_tenant(p_tenant_id,edge.parent_table,(root->>edge.field_name)::uuid);
  END IF;
  -- Exact parent links, beyond merely sharing the same connection.
  IF p_object_table='recovery_interventions' AND edge.parent_table='recovery_sequences'
     AND parent->>'opportunity_id' IS DISTINCT FROM root->>'opportunity_id' THEN
   RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_SEQUENCE_MISMATCH' USING ERRCODE='42501';
  END IF;
  IF p_object_table='order_attributions' AND
    ((edge.parent_table='recovery_sequences' AND root->>'opportunity_id' IS NOT NULL AND parent->>'opportunity_id' IS DISTINCT FROM root->>'opportunity_id')
     OR (edge.parent_table='recovery_interventions' AND
      ((root->>'recovery_id' IS NOT NULL AND parent->>'sequence_id' IS DISTINCT FROM root->>'recovery_id')
       OR (root->>'opportunity_id' IS NOT NULL AND parent->>'opportunity_id' IS DISTINCT FROM root->>'opportunity_id')))) THEN
   RAISE EXCEPTION 'SHOPIFY_REPLAY_OBJECT_GRAPH_ATTRIBUTION_MISMATCH' USING ERRCODE='42501';
  END IF;
 END LOOP;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.assert_shopify_replay_object_graph_tenant(uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.assert_shopify_replay_object_graph_tenant(uuid,text,uuid) TO service_role;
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
 PERFORM henvalt.assert_shopify_replay_object_graph_tenant(p_tenant_id,p_object_table,p_object_id);
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid) TO service_role;
COMMIT;
