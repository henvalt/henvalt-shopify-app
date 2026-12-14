-- A worker's lease proves authority to attempt work, not that work finished.
-- Keep the existing RPC signatures and the distinct payment handoff path.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.assert_shopify_replay_canonical_receipt(p_webhook_id uuid,p_job_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE w henvalt.webhook_events%ROWTYPE; v_correlation uuid; v_envelope jsonb; v_count integer;
BEGIN
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=p_webhook_id FOR SHARE NOWAIT;
 SELECT correlation_id INTO v_correlation FROM henvalt.background_jobs WHERE id=p_job_id;
 IF w.id IS NULL OR w.source IS DISTINCT FROM 'shopify'
 OR w.shopify_connection_id IS NULL OR w.metadata->>'ingress_hmac_verified' IS DISTINCT FROM 'true'
 THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_COMPLETION_RECEIPT_INVALID' USING ERRCODE='42501'; END IF;
 v_envelope:=(w.payload-'correlation_id')||jsonb_build_object('event_id',w.source_event_id);
 IF v_correlation IS NOT NULL THEN v_envelope:=v_envelope||jsonb_build_object('correlation_id',v_correlation); END IF;
 -- The older envelope-shaped canonical row remains admissible, but only
 -- for the exact original receipt. Do not silently choose among duplicates.
 SELECT count(*) INTO v_count FROM henvalt.canonical_events c
 WHERE c.webhook_event_id=w.id AND c.tenant_id=w.tenant_id;
 IF v_count<>1 OR NOT EXISTS(
  SELECT 1 FROM henvalt.canonical_events c
  WHERE c.webhook_event_id=w.id AND c.tenant_id=w.tenant_id AND c.shopify_connection_id=w.shopify_connection_id
    AND c.source=w.source AND c.source_event_id=w.source_event_id AND c.event_type=w.topic
    AND c.idempotency_key=w.idempotency_key AND (c.payload=w.payload OR c.payload=v_envelope)
 ) THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_CANONICAL_COMPLETION_EVIDENCE_REQUIRED' USING ERRCODE='42501'; END IF;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.assert_shopify_replay_canonical_receipt(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION henvalt.mark_webhook_processed_fenced(p_job_id uuid,p_worker_id text,p_lease_id uuid,p_webhook_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE w henvalt.webhook_events%ROWTYPE;
BEGIN
 PERFORM henvalt.assert_shopify_replay_webhook_for_write(p_job_id,p_worker_id,p_lease_id,p_webhook_id);
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=p_webhook_id FOR UPDATE NOWAIT;
 IF w.source IS DISTINCT FROM 'shopify' OR w.metadata->>'ingress_hmac_verified' IS DISTINCT FROM 'true' THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_COMPLETION_RECEIPT_INVALID' USING ERRCODE='42501'; END IF;
 -- Preserve previously processed historical receipts without rewriting them.
 IF w.processing_status='PROCESSED' THEN RETURN true; END IF;
 IF w.processing_status NOT IN ('PROCESSING','FAILED') THEN RETURN false; END IF;
 PERFORM henvalt.assert_shopify_replay_canonical_receipt(p_webhook_id,p_job_id);
 UPDATE henvalt.webhook_events SET processing_status='PROCESSED',processed_at=clock_timestamp() WHERE id=p_webhook_id;
 RETURN FOUND;
END;
$fn$;

CREATE OR REPLACE FUNCTION henvalt.mark_webhook_failed_fenced(p_job_id uuid,p_worker_id text,p_lease_id uuid,p_webhook_id uuid,p_error text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE w henvalt.webhook_events%ROWTYPE;
BEGIN
 PERFORM henvalt.assert_shopify_replay_webhook_for_write(p_job_id,p_worker_id,p_lease_id,p_webhook_id);
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=p_webhook_id FOR UPDATE NOWAIT;
 IF w.source IS DISTINCT FROM 'shopify' OR w.metadata->>'ingress_hmac_verified' IS DISTINCT FROM 'true' THEN
  RAISE EXCEPTION 'SHOPIFY_REPLAY_COMPLETION_RECEIPT_INVALID' USING ERRCODE='42501'; END IF;
 -- A delayed error cannot turn a successfully processed receipt into a retry.
 IF w.processing_status NOT IN ('PROCESSING','FAILED') THEN RETURN false; END IF;
 UPDATE henvalt.webhook_events SET processing_status='FAILED',processed_at=clock_timestamp(),
  metadata=coalesce(metadata,'{}'::jsonb)||jsonb_build_object('processing_error',p_error)
 WHERE id=p_webhook_id;
 RETURN FOUND;
END;
$fn$;

CREATE OR REPLACE FUNCTION henvalt.defer_payment_webhook_reconciliation_fenced(p_job_id uuid,p_worker_id text,p_lease_id uuid,p_webhook_id uuid,p_error text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE w henvalt.webhook_events%ROWTYPE; v_ack jsonb;
BEGIN
 PERFORM henvalt.assert_shopify_replay_webhook_for_write(p_job_id,p_worker_id,p_lease_id,p_webhook_id);
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=p_webhook_id FOR UPDATE NOWAIT;
 IF w.topic IS DISTINCT FROM 'order_transactions/create' OR w.processing_status NOT IN ('PROCESSING','FAILED')
 THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_PAYMENT_HANDOFF_TOPIC_OR_STATE_INVALID' USING ERRCODE='42501'; END IF;
 PERFORM henvalt.assert_shopify_replay_object_tenant(p_job_id,p_worker_id,p_lease_id,w.tenant_id,'customers',NULL);
 PERFORM henvalt.assert_shopify_replay_canonical_receipt(p_webhook_id,p_job_id);
 -- The existing reconciliation RPC owns the actual queue/processing state.
 -- Persist its affirmative result atomically with the exact job and lease;
 -- the completion RPC must not trust a Boolean sent back by n8n.
 v_ack:=jsonb_build_object('webhook_id',p_webhook_id,'lease_id',p_lease_id);
 IF EXISTS(SELECT 1 FROM henvalt.background_jobs j WHERE j.id=p_job_id AND j.payload->'deferred_payment_handoff'=v_ack) THEN RETURN true; END IF;
 IF henvalt.defer_payment_webhook_reconciliation(p_webhook_id,p_error) IS DISTINCT FROM true THEN RETURN false; END IF;
 UPDATE henvalt.background_jobs j SET payload=j.payload||jsonb_build_object('deferred_payment_handoff',v_ack),updated_at=clock_timestamp()
 WHERE j.id=p_job_id AND j.locked_by=p_worker_id AND j.lease_id=p_lease_id AND j.status='CLAIMED' AND j.lease_expires_at>clock_timestamp();
 IF NOT FOUND THEN RAISE EXCEPTION 'SHOPIFY_REPLAY_PAYMENT_HANDOFF_LEASE_LOST' USING ERRCODE='42501'; END IF;
 RETURN true;
END;
$fn$;

CREATE OR REPLACE FUNCTION henvalt.complete_shopify_replay_job(p_job_id uuid,p_worker_id text,p_lease_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $fn$
DECLARE j henvalt.background_jobs%ROWTYPE; w henvalt.webhook_events%ROWTYPE;
BEGIN
 SELECT * INTO j FROM henvalt.background_jobs b
 WHERE b.id=p_job_id AND b.job_type='process_shopify_webhook' AND b.status='CLAIMED'
 AND b.locked_by=p_worker_id AND b.lease_id=p_lease_id AND b.lease_expires_at>clock_timestamp()
 FOR UPDATE NOWAIT;
 IF NOT FOUND THEN RETURN false; END IF;
 -- Ingress takes the receipt lock before the job lock. Never wait in the
 -- opposite order; let the existing worker retry after contention.
 SELECT * INTO w FROM henvalt.webhook_events we
 WHERE we.id::text=j.payload->>'webhook_id' AND we.tenant_id=j.tenant_id
 FOR SHARE NOWAIT;
 IF NOT FOUND OR w.source IS DISTINCT FROM 'shopify' OR w.metadata->>'ingress_hmac_verified' IS DISTINCT FROM 'true' THEN RETURN false; END IF;
 IF w.processing_status IS DISTINCT FROM 'PROCESSED' THEN
  IF w.topic IS DISTINCT FROM 'order_transactions/create' OR w.processing_status NOT IN ('PROCESSING','FAILED')
  OR j.payload->'deferred_payment_handoff' IS DISTINCT FROM jsonb_build_object('webhook_id',w.id,'lease_id',p_lease_id)
  THEN RETURN false; END IF;
  PERFORM henvalt.assert_shopify_replay_canonical_receipt(w.id,j.id);
 END IF;
 UPDATE henvalt.background_jobs b SET status='SUCCEEDED',completed_at=clock_timestamp(),locked_at=NULL,locked_by=NULL,
  lease_id=NULL,lease_expires_at=NULL,updated_at=clock_timestamp()
 WHERE b.id=j.id AND b.lease_id=p_lease_id AND b.lease_expires_at>clock_timestamp();
 RETURN FOUND;
EXCEPTION WHEN lock_not_available THEN RETURN false;
END;
$fn$;

REVOKE ALL ON FUNCTION henvalt.mark_webhook_processed_fenced(uuid,text,uuid,uuid),
 henvalt.mark_webhook_failed_fenced(uuid,text,uuid,uuid,text),
 henvalt.defer_payment_webhook_reconciliation_fenced(uuid,text,uuid,uuid,text),
 henvalt.complete_shopify_replay_job(uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.mark_webhook_processed_fenced(uuid,text,uuid,uuid),
 henvalt.mark_webhook_failed_fenced(uuid,text,uuid,uuid,text),
 henvalt.defer_payment_webhook_reconciliation_fenced(uuid,text,uuid,uuid,text),
 henvalt.complete_shopify_replay_job(uuid,text,uuid) TO service_role;
COMMIT;
