-- Exercise signed ingress and the actual fenced canonical writer.
BEGIN;
-- The old fixture declares currency as bare character (one character).
-- This isolated case requires an ISO three-character currency. Roll the
-- fixture shape back afterwards; this is not a production schema change.
ALTER TABLE henvalt.canonical_events ALTER COLUMN currency TYPE character(3);
DO $$
DECLARE r record; w henvalt.webhook_events%ROWTYPE; j henvalt.background_jobs%ROWTYPE;
 lease uuid:=gen_random_uuid(); e record; dup record; raw jsonb; envelope jsonb; sig text; bad record;
BEGIN
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
 raw:='{"id":"fixture-checkout","customer":{"id":"a-customer"},"total_price":"42.00","currency":"USD","event_id":"body-controlled","idempotency_key":"body-controlled"}';
 sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
 SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-a.myshopify.com','checkouts/update','signed-replay-identity',sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
 IF r.http_status<>200 THEN RAISE EXCEPTION 'signed receipt not accepted'; END IF;
 SELECT * INTO w FROM henvalt.webhook_events WHERE id=r.webhook_id;
 UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='signed-replay-worker',locked_at=clock_timestamp(),lease_id=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=r.replay_job_id RETURNING * INTO j;
 envelope:=(raw-'correlation_id')||jsonb_build_object('event_id',w.source_event_id);
 IF j.correlation_id IS NOT NULL THEN envelope:=envelope||jsonb_build_object('correlation_id',j.correlation_id); END IF;
 FOR bad IN SELECT * FROM (VALUES
 ('shopify',w.topic,w.source_event_id,'bad-key',raw),
 ('internal',w.topic,w.source_event_id,w.idempotency_key,raw),
 ('shopify','orders/paid',w.source_event_id,w.idempotency_key,raw),
 ('shopify',w.topic,'wrong-delivery',w.idempotency_key,raw),
 ('shopify',w.topic,w.source_event_id,w.idempotency_key,raw||'{"total_price":"999.00"}'::jsonb),
 ('shopify',w.topic,w.source_event_id,w.idempotency_key,raw||'{"customer":{"id":"foreign"}}'::jsonb)
 ) v(src,topic,delivery,idem,body) LOOP
  BEGIN
   PERFORM henvalt.upsert_canonical_event_fenced(j.id,j.locked_by,lease,w.tenant_id,w.id,bad.topic,'RECOVERABLE',bad.src,bad.delivery,'a-customer',NULL,NULL,NULL,now(),42,'USD',bad.body,'{}',bad.idem,j.correlation_id);
   RAISE EXCEPTION 'substituted receipt accepted: %',bad;
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 END LOOP;
 IF EXISTS(SELECT 1 FROM henvalt.canonical_events WHERE webhook_event_id=w.id) THEN RAISE EXCEPTION 'denial persisted event'; END IF;
 SELECT * INTO e FROM henvalt.upsert_canonical_event_fenced(j.id,j.locked_by,lease,w.tenant_id,w.id,w.topic,'RECOVERABLE','shopify',w.source_event_id,'a-customer',NULL,NULL,NULL,now(),42,'USD',envelope,jsonb_build_object('shopify_connection_id',fixture.id(13),'shop_domain','fake.myshopify.com','ingress_hmac_verified',false),w.idempotency_key,j.correlation_id);
 IF e.event_id IS NULL OR e.is_duplicate OR NOT EXISTS(SELECT 1 FROM henvalt.canonical_events ce WHERE ce.id=e.event_id AND ce.payload=raw AND ce.currency='USD' AND ce.shopify_connection_id=fixture.id(11) AND ce.metadata->>'shop_domain'='fixture-a.myshopify.com' AND ce.metadata->>'ingress_hmac_verified'='true') THEN RAISE EXCEPTION 'canonical evidence not authoritative'; END IF;
 SELECT * INTO dup FROM henvalt.upsert_canonical_event_fenced(j.id,j.locked_by,lease,w.tenant_id,w.id,w.topic,'RECOVERABLE','shopify',w.source_event_id,'a-customer',NULL,NULL,NULL,now(),42,'USD',raw,'{}',w.idempotency_key,j.correlation_id);
 IF dup.event_id IS DISTINCT FROM e.event_id OR dup.is_duplicate IS NOT TRUE THEN RAISE EXCEPTION 'duplicate receipt not idempotent'; END IF;
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
 BEGIN
  PERFORM henvalt.upsert_canonical_event_fenced(j.id,j.locked_by,lease,w.tenant_id,w.id,w.topic,'RECOVERABLE','shopify',w.source_event_id,'a-customer',NULL,NULL,NULL,now(),42,'USD',raw,'{}',w.idempotency_key,j.correlation_id);
  RAISE EXCEPTION 'disconnected replay accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 RAISE NOTICE 'PASS signed canonical replay: source, topic, delivery, key, customer and amount substitution denied; raw evidence preserved; duplicate exact; disconnected denied';
END $$;
ROLLBACK;
