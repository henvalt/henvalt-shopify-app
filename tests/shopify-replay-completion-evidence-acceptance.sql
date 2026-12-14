-- Actual fenced RPCs and completion state transitions. The original payment
-- reconciliation implementation is absent from tracked source, so the
-- explicit fixture adapter below tests only the wrapper's affirmative/negative
-- result and the durable lease-bound acknowledgement, not its legacy internals.
BEGIN;
ALTER TABLE henvalt.canonical_events ALTER COLUMN currency TYPE character(3);
CREATE OR REPLACE FUNCTION henvalt.defer_payment_webhook_reconciliation(p_webhook_id uuid,p_error text DEFAULT 'payment_order_not_projected_or_not_linkable')
RETURNS boolean LANGUAGE plpgsql AS $fn$
BEGIN
 INSERT INTO henvalt.replay_fence_test_calls(function_name) VALUES ('defer_payment_webhook_reconciliation');
 RETURN p_error IS DISTINCT FROM 'fixture-negative-result';
END;
$fn$;
DO $$
DECLARE r record; w henvalt.webhook_events%ROWTYPE; j henvalt.background_jobs%ROWTYPE; raw jsonb; sig text; e record;
 lease uuid; new_lease uuid; topic text; d text; calls integer; prev timestamptz; before_state text;
BEGIN
 UPDATE henvalt.shopify_connections SET active=true WHERE id IN (fixture.id(11),fixture.id(12));
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
 FOR d IN SELECT unnest(ARRAY['ordinary','payment']) LOOP
  topic:=CASE WHEN d='payment' THEN 'order_transactions/create' ELSE 'shop/update' END;
  raw:=jsonb_build_object('id','completion-'||d,'currency','USD');
  sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
  SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-a.myshopify.com',topic,'completion-evidence-'||d,sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
  IF r.http_status<>200 OR r.replay_job_id IS NULL THEN RAISE EXCEPTION 'fixture ingress failed'; END IF;
  SELECT * INTO w FROM henvalt.webhook_events WHERE id=r.webhook_id;
  lease:=gen_random_uuid();
  UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='completion-worker',locked_at=clock_timestamp(),lease_id=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=r.replay_job_id RETURNING * INTO j;
  IF henvalt.complete_shopify_replay_job(j.id,j.locked_by,lease) IS DISTINCT FROM false THEN RAISE EXCEPTION 'unprocessed receipt completed'; END IF;
  BEGIN
   PERFORM henvalt.mark_webhook_processed_fenced(j.id,j.locked_by,lease,w.id);
   RAISE EXCEPTION 'missing canonical event accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  SELECT * INTO e FROM henvalt.upsert_canonical_event_fenced(j.id,j.locked_by,lease,w.tenant_id,w.id,w.topic,'OTHER','shopify',w.source_event_id,NULL,NULL,NULL,NULL,now(),0,'USD',raw,'{}',w.idempotency_key,j.correlation_id);
  IF e.event_id IS NULL OR e.is_duplicate THEN RAISE EXCEPTION 'canonical event not persisted'; END IF;
  IF henvalt.complete_shopify_replay_job(j.id,j.locked_by,lease) IS DISTINCT FROM false THEN RAISE EXCEPTION 'canonical persistence alone completed the job'; END IF;
  IF d='ordinary' THEN
   BEGIN
    PERFORM henvalt.defer_payment_webhook_reconciliation_fenced(j.id,j.locked_by,lease,w.id,'fixture');
    RAISE EXCEPTION 'ordinary receipt entered payment reconciliation';
   EXCEPTION WHEN insufficient_privilege THEN NULL; END;
   IF henvalt.mark_webhook_processed_fenced(j.id,j.locked_by,lease,w.id) IS DISTINCT FROM true THEN RAISE EXCEPTION 'processed marker rejected'; END IF;
   SELECT processed_at INTO prev FROM henvalt.webhook_events WHERE id=w.id;
   IF henvalt.mark_webhook_failed_fenced(j.id,j.locked_by,lease,w.id,'late error') IS DISTINCT FROM false THEN RAISE EXCEPTION 'late failure demoted success'; END IF;
   IF henvalt.mark_webhook_processed_fenced(j.id,j.locked_by,lease,w.id) IS DISTINCT FROM true OR NOT EXISTS(
    SELECT 1 FROM henvalt.webhook_events WHERE id=w.id AND processing_status='PROCESSED' AND processed_at=prev
   ) THEN RAISE EXCEPTION 'processed marker was not idempotent'; END IF;
   IF henvalt.complete_shopify_replay_job(j.id,j.locked_by,lease) IS DISTINCT FROM true THEN RAISE EXCEPTION 'processed job could not complete'; END IF;
  ELSE
   IF henvalt.defer_payment_webhook_reconciliation_fenced(j.id,j.locked_by,lease,w.id,'fixture-negative-result') IS DISTINCT FROM false
   OR henvalt.complete_shopify_replay_job(j.id,j.locked_by,lease) IS DISTINCT FROM false THEN RAISE EXCEPTION 'negative handoff completed'; END IF;
   SELECT count(*) INTO calls FROM henvalt.replay_fence_test_calls WHERE function_name='defer_payment_webhook_reconciliation';
   IF henvalt.defer_payment_webhook_reconciliation_fenced(j.id,j.locked_by,lease,w.id,'fixture-accepted') IS DISTINCT FROM true
   OR henvalt.defer_payment_webhook_reconciliation_fenced(j.id,j.locked_by,lease,w.id,'fixture-accepted') IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'handoff acknowledgement failed'; END IF;
   IF (SELECT count(*) FROM henvalt.replay_fence_test_calls WHERE function_name='defer_payment_webhook_reconciliation')<>calls+1 THEN RAISE EXCEPTION 'same lease repeated handoff'; END IF;
   new_lease:=gen_random_uuid();
   UPDATE henvalt.background_jobs SET lease_id=new_lease,locked_by='replacement-worker',lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=j.id;
   IF henvalt.complete_shopify_replay_job(j.id,'completion-worker',lease) IS DISTINCT FROM false
   OR henvalt.complete_shopify_replay_job(j.id,'replacement-worker',new_lease) IS DISTINCT FROM false THEN RAISE EXCEPTION 'stale acknowledgement completed a replacement lease'; END IF;
   IF henvalt.defer_payment_webhook_reconciliation_fenced(j.id,'replacement-worker',new_lease,w.id,'fixture-accepted') IS DISTINCT FROM true
   OR henvalt.complete_shopify_replay_job(j.id,'replacement-worker',new_lease) IS DISTINCT FROM true THEN RAISE EXCEPTION 'current acknowledged handoff did not complete'; END IF;
   IF NOT EXISTS(SELECT 1 FROM henvalt.webhook_events WHERE id=w.id AND processing_status='PROCESSING') THEN RAISE EXCEPTION 'handoff test unexpectedly marked receipt processed'; END IF;
  END IF;
  IF NOT EXISTS(SELECT 1 FROM henvalt.background_jobs WHERE id=j.id AND status='SUCCEEDED' AND lease_id IS NULL AND lease_expires_at IS NULL AND locked_by IS NULL) THEN RAISE EXCEPTION 'terminal job retained lease'; END IF;
  IF henvalt.complete_shopify_replay_job(j.id,j.locked_by,lease) IS DISTINCT FROM false THEN RAISE EXCEPTION 'terminal lease reused'; END IF;
 END LOOP;
 IF has_function_privilege('anon','henvalt.complete_shopify_replay_job(uuid,text,uuid)','execute')
 OR has_function_privilege('authenticated','henvalt.mark_webhook_processed_fenced(uuid,text,uuid,uuid)','execute')
 OR has_function_privilege('service_role','henvalt.assert_shopify_replay_canonical_receipt(uuid,uuid)','execute')
 THEN RAISE EXCEPTION 'unexpected completion RPC grants'; END IF;
 RAISE NOTICE 'PASS replay completion evidence: unprocessed and canonical-only denied; processed marker monotonic; payment handoff topic/negative/stale lease denied; exact acknowledged handoff completes (legacy deferral adapter)';
END $$;
ROLLBACK;
