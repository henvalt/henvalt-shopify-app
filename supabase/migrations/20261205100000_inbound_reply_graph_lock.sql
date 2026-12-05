-- Candidate-only extension to PR #46: serialize inbound replies with the
-- same opportunity graph mutex before mutating conversation/recovery state.
-- This is intentionally guarded against an unexpected production function body.
BEGIN;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_old text;
  v_new text;
BEGIN
  v_oid := to_regprocedure('henvalt.process_mailersend_inbound_reply(jsonb,text)');
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'INBOUND_REPLY_GRAPH_LOCK_ROUTINE_MISSING';
  END IF;

  v_definition := pg_get_functiondef(v_oid);
  IF position('lock_recovery_graph_for_mutation' IN v_definition) > 0 THEN
    RAISE EXCEPTION 'INBOUND_REPLY_GRAPH_LOCK_ALREADY_PRESENT';
  END IF;

  v_old := E'      AND lower(c.email) = v_sender\n    LIMIT 1;\n  END IF;\n\n  INSERT INTO henvalt.provider_events (';
  v_new := E'      AND lower(c.email) = v_sender\n    LIMIT 1;\n  END IF;\n\n  -- The first lookup is non-locking only to discover the opportunity mutex key.\n  -- Re-read and lock the conversation after taking the graph mutex, preserving\n  -- the global graph-lock-before-row-lock order used by the recovery lifecycle.\n  IF v_conversation IS NOT NULL THEN\n    PERFORM henvalt.lock_recovery_graph_for_mutation(v_tenant, v_opportunity);\n\n    SELECT cc.tenant_id, cc.id, cc.customer_id, cc.opportunity_id, cc.recovery_id\n      INTO v_tenant, v_conversation, v_customer, v_opportunity, v_recovery\n    FROM henvalt.customer_conversations cc\n    JOIN henvalt.customers c ON c.id = cc.customer_id AND c.tenant_id = cc.tenant_id\n    JOIN henvalt.tenants t ON t.id = cc.tenant_id\n    WHERE cc.id = v_conversation\n      AND cc.status NOT IN (''OPTED_OUT'',''CLOSED'')\n      AND t.status = ''ACTIVE''\n      AND lower(c.email) = v_sender\n    FOR UPDATE OF cc;\n\n    IF NOT FOUND THEN\n      v_tenant := NULL;\n      v_customer := NULL;\n      v_conversation := NULL;\n      v_opportunity := NULL;\n      v_recovery := NULL;\n    END IF;\n  END IF;\n\n  INSERT INTO henvalt.provider_events (';

  v_patched := replace(v_definition, v_old, v_new);
  IF v_patched = v_definition THEN
    RAISE EXCEPTION 'INBOUND_REPLY_GRAPH_LOCK_ANCHOR_MISMATCH';
  END IF;

  EXECUTE v_patched;
END;
$patch$;

COMMIT;
