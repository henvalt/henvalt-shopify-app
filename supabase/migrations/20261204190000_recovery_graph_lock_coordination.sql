-- Per-opportunity transaction lock for coordinated recovery lifecycle mutations.
-- Candidate-only: the helper serializes cooperating RPCs before they take row locks.
-- Multi-opportunity operations acquire these locks in UUID order.
-- This does not protect direct SQL writers or unpatched RPCs; the inventory/test
-- suite must be completed before this is considered a complete concurrency control.
BEGIN;

CREATE OR REPLACE FUNCTION henvalt.lock_recovery_graph_for_mutation(
  p_tenant_id uuid,
  p_opportunity_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','pg_temp'
AS $function$
BEGIN
  IF p_tenant_id IS NULL OR p_opportunity_id IS NULL THEN
    RAISE EXCEPTION 'RECOVERY_GRAPH_LOCK_IDENTITY_REQUIRED' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'henvalt:recovery-graph:'||p_tenant_id::text||':'||p_opportunity_id::text,
      0
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION henvalt.lock_recovery_graph_for_mutation(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_old text;
  v_new text;
BEGIN
  -- create_intervention: acquire the graph mutex before its first sequence lock.
  v_oid:=to_regprocedure('henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamptz,text,text,text,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_INTERVENTION_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_INTERVENTION_ALREADY_PATCHED'; END IF;
  v_old:=E'  SELECT * INTO v_recovery\n  FROM henvalt.recovery_sequences\n  WHERE id=p_recovery_id\n  FOR UPDATE;';
  v_new:=E'  SELECT * INTO v_recovery\n  FROM henvalt.recovery_sequences\n  WHERE id=p_recovery_id;\n  IF NOT FOUND THEN RAISE EXCEPTION ''Recovery sequence not found: %'',p_recovery_id; END IF;\n  PERFORM henvalt.lock_recovery_graph_for_mutation(v_recovery.tenant_id,v_recovery.opportunity_id);\n  SELECT * INTO v_recovery\n  FROM henvalt.recovery_sequences\n  WHERE id=p_recovery_id\n  FOR UPDATE;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_INTERVENTION_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- create_delivery_request: discover graph identity without locking, then serialize before parent/child locks.
  v_oid:=to_regprocedure('henvalt.create_delivery_request(uuid,uuid,text,henvalt.delivery_mode,text,text,text,timestamptz,text,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_DELIVERY_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_DELIVERY_ALREADY_PATCHED'; END IF;
  v_old:=E'  SELECT tenant_id, sequence_id, opportunity_id, channel\n    INTO v_tenant_id, v_recovery_id, v_opportunity_id, v_channel\n    FROM henvalt.recovery_interventions\n   WHERE id = p_intervention_id\n   FOR UPDATE;';
  v_new:=E'  SELECT tenant_id, sequence_id, opportunity_id, channel\n    INTO v_tenant_id, v_recovery_id, v_opportunity_id, v_channel\n    FROM henvalt.recovery_interventions\n   WHERE id = p_intervention_id;\n\n  IF v_tenant_id IS NULL THEN RAISE EXCEPTION ''Intervention not found''; END IF;\n  PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant_id,v_opportunity_id);\n\n  SELECT tenant_id, sequence_id, opportunity_id, channel\n    INTO v_tenant_id, v_recovery_id, v_opportunity_id, v_channel\n    FROM henvalt.recovery_interventions\n   WHERE id = p_intervention_id\n   FOR UPDATE;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_DELIVERY_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Authorization: the PR #42 replacement had reverted the earlier intervention-first lock.
  v_oid:=to_regprocedure('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_AUTHORIZATION_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_AUTHORIZATION_ALREADY_PATCHED'; END IF;
  v_old:=E'BEGIN\n  SELECT status INTO v_tenant_status FROM henvalt.tenants WHERE id = p_tenant_id;';
  v_new:=E'BEGIN\n  PERFORM henvalt.lock_recovery_graph_for_mutation(p_tenant_id,p_opportunity_id);\n  SELECT status INTO v_tenant_status FROM henvalt.tenants WHERE id = p_tenant_id;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_AUTHORIZATION_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Delivery result: parent-first delivery lock migration runs earlier; add graph mutex before it.
  v_oid:=to_regprocedure('henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_RESULT_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_RESULT_ALREADY_PATCHED'; END IF;
  v_old:='PERFORM 1 FROM henvalt.recovery_interventions WHERE id = v_intervention_id AND tenant_id = v_tenant_id FOR UPDATE;';
  v_new:='PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant_id,(SELECT opportunity_id FROM henvalt.recovery_interventions WHERE id=v_intervention_id AND tenant_id=v_tenant_id));'||E'\n  '||v_old;
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_RESULT_PARENT_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Suppression: acquire every affected opportunity mutex in stable UUID order before any graph UPDATE.
  v_oid:=to_regprocedure('henvalt.suppress_customer_recovery(uuid,uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_SUPPRESSION_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_SUPPRESSION_ALREADY_PATCHED'; END IF;
  v_patched:=replace(v_definition,
    '  v_rejected_deliveries integer := 0;',
    '  v_rejected_deliveries integer := 0;'||E'\n  v_opportunity_id uuid;');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_SUPPRESSION_VARIABLE_ANCHOR_MISMATCH'; END IF;
  v_definition:=v_patched;
  v_old:=E'  IF p_tenant_id IS NULL OR p_customer_id IS NULL THEN\n    RAISE EXCEPTION ''TENANT_AND_CUSTOMER_REQUIRED'' USING ERRCODE = ''22023'';\n  END IF;';
  v_new:=v_old||E'\n\n  FOR v_opportunity_id IN\n    SELECT o.id FROM henvalt.opportunities o\n    WHERE o.tenant_id=p_tenant_id AND o.customer_id=p_customer_id\n    ORDER BY o.id\n  LOOP\n    PERFORM henvalt.lock_recovery_graph_for_mutation(p_tenant_id,v_opportunity_id);\n  END LOOP;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_SUPPRESSION_ENTRY_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- stop_recovery_after_order: resolve the graph without row locks, then serialize before settlement updates.
  v_oid:=to_regprocedure('henvalt.stop_recovery_after_order(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_ORDER_STOP_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_ORDER_STOP_ALREADY_PATCHED'; END IF;
  v_old:=E'  IF v_recovery_id IS NULL THEN\n    RETURN false;\n  END IF;';
  v_new:=v_old||E'\n\n  PERFORM henvalt.lock_recovery_graph_for_mutation(\n    v_tenant_id,\n    (SELECT rs.opportunity_id FROM henvalt.recovery_sequences rs WHERE rs.id=v_recovery_id AND rs.tenant_id=v_tenant_id)\n  );';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_ORDER_STOP_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Claim/failure transitions: discover tenant+opportunity without locks, then lock before intervention row.
  v_oid:=to_regprocedure('henvalt.claim_intervention_for_send(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_CLAIM_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_CLAIM_ALREADY_PATCHED'; END IF;
  v_old:=E'BEGIN\n\n  SELECT status';
  v_new:=E'BEGIN\n\n  IF EXISTS (SELECT 1 FROM henvalt.recovery_interventions WHERE id=p_intervention_id) THEN\n    PERFORM henvalt.lock_recovery_graph_for_mutation(\n      (SELECT tenant_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id),\n      (SELECT opportunity_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id)\n    );\n  END IF;\n\n  SELECT status';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CLAIM_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  v_oid:=to_regprocedure('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_FAILURE_RESOLUTION_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_FAILURE_RESOLUTION_ALREADY_PATCHED'; END IF;
  v_old:=E'BEGIN\n  IF p_final_status';
  v_new:=E'BEGIN\n  IF EXISTS (SELECT 1 FROM henvalt.recovery_interventions WHERE id=p_intervention_id) THEN\n    PERFORM henvalt.lock_recovery_graph_for_mutation(\n      (SELECT tenant_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id),\n      (SELECT opportunity_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id)\n    );\n  END IF;\n  IF p_final_status';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_FAILURE_RESOLUTION_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Consent revocation updates the same four graph levels as customer suppression.
  v_oid:=to_regprocedure('henvalt.apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_CONSENT_UPDATE_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_CONSENT_UPDATE_ALREADY_PATCHED'; END IF;
  v_patched:=replace(v_definition,
    '  v_rejected_deliveries integer := 0;',
    '  v_rejected_deliveries integer := 0;'||E'\n  v_opportunity_id uuid;');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CONSENT_VARIABLE_ANCHOR_MISMATCH'; END IF;
  v_definition:=v_patched;
  v_old:=E'  IF p_email_consent IS FALSE THEN\n    IF lower(coalesce(p_metadata->>''consent_state'',''''))=''unsubscribed'' THEN';
  v_new:=E'  IF p_email_consent IS FALSE THEN\n    FOR v_opportunity_id IN\n      SELECT o.id FROM henvalt.opportunities o\n      WHERE o.tenant_id=p_tenant_id AND o.customer_id=v_customer_id\n      ORDER BY o.id\n    LOOP\n      PERFORM henvalt.lock_recovery_graph_for_mutation(p_tenant_id,v_opportunity_id);\n    END LOOP;\n\n    IF lower(coalesce(p_metadata->>''consent_state'',''''))=''unsubscribed'' THEN';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CONSENT_ENTRY_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Sender-profile completion revisits skipped opportunities; acquire graph mutex before its FOR UPDATE opportunity scan.
  v_oid:=to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_SENDER_PROFILE_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_SENDER_PROFILE_ALREADY_PATCHED'; END IF;
  v_old:=E'    FOR UPDATE\n  LOOP\n    v_eligibility := henvalt.evaluate_eligibility(v_opportunity.id);';
  v_new:=E'  LOOP\n    PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant.id,v_opportunity.id);\n    PERFORM 1 FROM henvalt.opportunities WHERE id=v_opportunity.id AND tenant_id=v_tenant.id FOR UPDATE;\n    v_eligibility := henvalt.evaluate_eligibility(v_opportunity.id);';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_SENDER_PROFILE_LOOP_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
