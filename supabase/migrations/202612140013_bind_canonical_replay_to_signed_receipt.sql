-- Retain the existing RPC signature and receipt-specific key; never trust a
-- reconstructed replay body as new signed evidence.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.upsert_canonical_event_fenced(
  p_job_id uuid,p_worker_id text,p_lease_id uuid,p_tenant_id uuid,p_webhook_event_id uuid,
  p_event_type text,p_event_class henvalt.event_class,p_source text,p_source_event_id text,
  p_customer_reference text,p_email text,p_anonymous_reference text,p_session_reference text,
  p_occurred_at timestamptz,p_value_at_risk numeric,p_currency character,p_payload jsonb,
  p_metadata jsonb,p_idempotency_key text,p_correlation_id uuid
) RETURNS TABLE(event_id uuid,is_duplicate boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE w henvalt.webhook_events%ROWTYPE; v_job_correlation uuid; v_envelope jsonb;
 v_payload jsonb; v_existing henvalt.canonical_events%ROWTYPE; v_count int;
BEGIN
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,p_tenant_id,'customers',NULL);
 PERFORM henvalt.assert_shopify_replay_webhook_for_write(p_job_id,p_worker_id,p_lease_id,p_webhook_event_id);
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=p_webhook_event_id AND tenant_id=p_tenant_id FOR SHARE;
 SELECT correlation_id INTO v_job_correlation FROM henvalt.background_jobs WHERE id=p_job_id;
 v_envelope:=(w.payload-'correlation_id')||jsonb_build_object('event_id',w.source_event_id);
 IF v_job_correlation IS NOT NULL THEN v_envelope:=v_envelope||jsonb_build_object('correlation_id',v_job_correlation); END IF;
 IF w.id IS NULL OR p_source IS DISTINCT FROM 'shopify'
   OR p_source_event_id IS DISTINCT FROM w.source_event_id OR p_event_type IS DISTINCT FROM w.topic
   OR p_idempotency_key IS DISTINCT FROM w.idempotency_key
   OR (p_payload IS DISTINCT FROM w.payload AND p_payload IS DISTINCT FROM v_envelope)
   OR (p_metadata IS NOT NULL AND jsonb_typeof(p_metadata) IS DISTINCT FROM 'object')
 THEN RAISE EXCEPTION 'SHOPIFY_CANONICAL_REPLAY_RECEIPT_MISMATCH' USING ERRCODE='42501'; END IF;
 v_payload:=w.payload;
 -- Existing envelope-shaped rows can be replayed without rewriting them.
 -- Incompatible or ambiguous legacy keys require reconciliation, not a new event.
 SELECT count(*) INTO v_count FROM henvalt.canonical_events ce WHERE ce.tenant_id=p_tenant_id AND ce.webhook_event_id=w.id;
 IF v_count>1 THEN RAISE EXCEPTION 'SHOPIFY_CANONICAL_REPLAY_AMBIGUOUS_HISTORY' USING ERRCODE='23514'; END IF;
 IF v_count=1 THEN
  SELECT * INTO v_existing FROM henvalt.canonical_events ce WHERE ce.tenant_id=p_tenant_id AND ce.webhook_event_id=w.id FOR SHARE;
  IF v_existing.idempotency_key IS DISTINCT FROM w.idempotency_key OR v_existing.source IS DISTINCT FROM 'shopify'
    OR v_existing.source_event_id IS DISTINCT FROM w.source_event_id OR v_existing.event_type IS DISTINCT FROM w.topic
    OR v_existing.shopify_connection_id IS DISTINCT FROM w.shopify_connection_id
    OR (v_existing.payload IS DISTINCT FROM w.payload AND v_existing.payload IS DISTINCT FROM v_envelope)
  THEN RAISE EXCEPTION 'SHOPIFY_CANONICAL_REPLAY_INCOMPATIBLE_HISTORY' USING ERRCODE='23514'; END IF;
  v_payload:=v_existing.payload;
 END IF;
 RETURN QUERY SELECT * FROM henvalt.upsert_canonical_event(
  p_tenant_id,w.id,w.topic,p_event_class,'shopify',w.source_event_id,
  p_customer_reference,p_email,p_anonymous_reference,p_session_reference,p_occurred_at,p_value_at_risk,p_currency,
  v_payload,coalesce(p_metadata,'{}'::jsonb)||jsonb_build_object(
   'shopify_connection_id',w.shopify_connection_id,'shop_domain',w.metadata->>'shop_domain',
   'shopify_webhook_id',w.source_event_id,'shopify_topic',w.topic,'ingress_hmac_verified',true),
  w.idempotency_key,coalesce(v_job_correlation,p_correlation_id));
END;
$function$;
REVOKE ALL ON FUNCTION henvalt.upsert_canonical_event_fenced(uuid,text,uuid,uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.upsert_canonical_event_fenced(uuid,text,uuid,uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid) TO service_role;
COMMIT;
