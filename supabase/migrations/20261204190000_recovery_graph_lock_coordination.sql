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
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'RECOVERY_GRAPH_LOCK_TENANT_REQUIRED' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'henvalt:recovery-graph:'||p_tenant_id::text||':'||COALESCE(p_opportunity_id::text,'unscoped'),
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
  v_patched:=regexp_replace(
    v_definition,
    '(BEGIN[[:space:]]+)(SELECT status)',
    E'\\1IF EXISTS (SELECT 1 FROM henvalt.recovery_interventions WHERE id=p_intervention_id) THEN PERFORM henvalt.lock_recovery_graph_for_mutation((SELECT tenant_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id),(SELECT opportunity_id FROM henvalt.recovery_interventions WHERE id=p_intervention_id)); END IF; \\2',
    'n'
  );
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

  -- Token release is a separate transaction from authorization; take the same graph mutex before claiming provider egress.
  v_oid:=to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_PROVIDER_TOKEN_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_PROVIDER_TOKEN_ALREADY_PATCHED'; END IF;
  v_old:=E'  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN\n    RAISE EXCEPTION ''DELIVERY_IDENTITY_REQUIRED'' USING ERRCODE = ''22023'';\n  END IF;';
  v_new:=v_old||E'\n\n  PERFORM henvalt.lock_recovery_graph_for_mutation(\n    p_tenant_id,\n    (SELECT ri.opportunity_id FROM henvalt.delivery_requests dr JOIN henvalt.recovery_interventions ri ON ri.id=dr.intervention_id AND ri.tenant_id=dr.tenant_id WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id)\n  );';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_PROVIDER_TOKEN_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Accepted-delivery follow-up can close a sequence or create its next step.
  v_oid:=to_regprocedure('henvalt.schedule_next_recovery_intervention(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_SCHEDULE_NEXT_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_SCHEDULE_NEXT_ALREADY_PATCHED'; END IF;
  v_old:=E'  if not found or v_opportunity.status <> ''ELIGIBLE'' then\n    return jsonb_build_object(''scheduled'', false, ''reason'', ''opportunity_not_open'');\n  end if;';
  v_new:=v_old||E'\n\n  perform henvalt.lock_recovery_graph_for_mutation(v_opportunity.tenant_id,v_opportunity.id);\n  -- Re-read all parent state after acquiring the mutex; the earlier reads were discovery only.\n  select * into v_delivery from henvalt.delivery_requests where id=p_delivery_request_id;\n  select * into v_intervention from henvalt.recovery_interventions where id=v_delivery.intervention_id and tenant_id=v_delivery.tenant_id;\n  select * into v_sequence from henvalt.recovery_sequences where id=v_intervention.sequence_id and tenant_id=v_intervention.tenant_id;\n  select * into v_opportunity from henvalt.opportunities where id=v_intervention.opportunity_id and tenant_id=v_intervention.tenant_id;\n  if v_delivery.status not in (''ACCEPTED'',''DELIVERED'') or v_intervention.status not in (''SENT'',''DELIVERED'') or v_sequence.status not in (''SCHEDULED'',''ACTIVE'') or v_opportunity.status <> ''ELIGIBLE'' then\n    return jsonb_build_object(''scheduled'',false,''reason'',''recovery_state_changed'');\n  end if;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_SCHEDULE_NEXT_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Ledger settlement mutates opportunity and sequence state.
  v_oid:=to_regprocedure('henvalt.post_recovery_to_ledger(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_LEDGER_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_LEDGER_ALREADY_PATCHED'; END IF;
  v_old:=E'  IF v_tenant_id IS NULL THEN\n    RAISE EXCEPTION ''Attribution not found'';\n  END IF;';
  v_new:=v_old||E'\n  IF v_opportunity_id IS NOT NULL THEN\n    PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant_id,v_opportunity_id);\n  END IF;';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_LEDGER_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Stale intervention recovery scans and mutates many graphs; acquire locks in stable tenant/opportunity order first.
  v_oid:=to_regprocedure('henvalt.recover_stale_interventions(integer)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_STALE_RECOVERY_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_STALE_RECOVERY_ALREADY_PATCHED'; END IF;
  v_patched:=replace(v_definition,'  v_count integer;','  v_count integer;'||E'\n  v_graph record;');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_STALE_RECOVERY_VARIABLE_ANCHOR_MISMATCH'; END IF;
  v_definition:=v_patched;
  v_old:=E'  UPDATE henvalt.recovery_interventions ri\n     SET status = ''READY'',';
  v_new:=E'  FOR v_graph IN\n    SELECT DISTINCT ri.tenant_id,ri.opportunity_id\n    FROM henvalt.recovery_interventions ri\n    WHERE ri.status = ''SENDING''\n      AND ri.updated_at < now() - make_interval(secs => p_stale_after_seconds)\n      AND NOT EXISTS (SELECT 1 FROM henvalt.delivery_requests dr WHERE dr.tenant_id=ri.tenant_id AND dr.intervention_id=ri.id AND dr.status <> ''PENDING'')\n    ORDER BY ri.tenant_id,ri.opportunity_id\n  LOOP\n    PERFORM henvalt.lock_recovery_graph_for_mutation(v_graph.tenant_id,v_graph.opportunity_id);\n  END LOOP;\n\n  UPDATE henvalt.recovery_interventions ri\n     SET status = ''READY'',';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_STALE_RECOVERY_ENTRY_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Direct eligibility updates and sequence creation must join the same graph mutex.
  v_oid:=to_regprocedure('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_ELIGIBILITY_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_ELIGIBILITY_ALREADY_PATCHED'; END IF;
  v_old:=E'BEGIN\\n  IF p_status NOT IN';
  v_new:=E'BEGIN\\n  PERFORM henvalt.lock_recovery_graph_for_mutation((SELECT tenant_id FROM henvalt.opportunities WHERE id=p_opportunity_id),p_opportunity_id);\\n  IF p_status NOT IN';
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_ELIGIBILITY_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  v_oid:=to_regprocedure('henvalt.create_recovery_sequence(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_SEQUENCE_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_SEQUENCE_ALREADY_PATCHED'; END IF;
  v_patched:=regexp_replace(
    v_definition,
    '(BEGIN[[:space:]]+)(SELECT[[:space:]]+\\*[[:space:]]+INTO[[:space:]]+v_opportunity)',
    E'\\1PERFORM henvalt.lock_recovery_graph_for_mutation((SELECT tenant_id FROM henvalt.opportunities WHERE id=p_opportunity_id),p_opportunity_id); \\2',
    'n'
  );
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_CREATE_SEQUENCE_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  -- Retain graph serialization even for the allowlisted one-off test endpoints.
  v_oid:=to_regprocedure('henvalt.prepare_one_off_test_delivery(uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_PREPARE_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_PREPARE_ALREADY_PATCHED'; END IF;
  v_old:='  SELECT * INTO v_op';
  v_new:='  PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant_id,p_opportunity_id);'||E'\\n  '||v_old;
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_PREPARE_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;

  v_oid:=to_regprocedure('henvalt.reauthorize_one_off_test_delivery(uuid,text)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_REAUTHORIZE_MISSING'; END IF;
  v_definition:=pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition)>0 THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_REAUTHORIZE_ALREADY_PATCHED'; END IF;
  v_old:='  SELECT * INTO v_request';
  v_new:='  PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant_id,v_opportunity_id);'||E'\\n  '||v_old;
  v_patched:=replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'GRAPH_LOCK_ONE_OFF_REAUTHORIZE_ANCHOR_MISMATCH'; END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
