DO $$
DECLARE other_id uuid; first_id uuid;
BEGIN
 SELECT id INTO first_id FROM henvalt.canonical_events WHERE tenant_id='00000000-0000-4000-8000-000000000001' AND idempotency_key='fixture-key';
 IF first_id IS NULL OR (SELECT count(*) FROM henvalt.canonical_events WHERE tenant_id='00000000-0000-4000-8000-000000000001' AND idempotency_key='fixture-key')<>1 THEN
   RAISE EXCEPTION 'concurrent retries failed to converge';
 END IF;
 IF (SELECT shopify_connection_id FROM henvalt.canonical_events WHERE id=first_id) IS DISTINCT FROM '00000000-0000-4000-8000-000000000011'::uuid THEN
   RAISE EXCEPTION 'canonical event did not inherit inbox connection';
 END IF;
 BEGIN
   PERFORM * FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000022','checkouts/update','RECOVERABLE','shopify','delivery-b',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
   RAISE EXCEPTION 'other shop was accepted as duplicate';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'CANONICAL_EVENT_IDEMPOTENCY_IDENTITY_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
   PERFORM * FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000021','checkouts/update','RECOVERABLE','shopify','delivery-a',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"changed"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
   RAISE EXCEPTION 'conflicting payload was accepted as duplicate';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'CANONICAL_EVENT_IDEMPOTENCY_IDENTITY_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
   PERFORM * FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000023','checkouts/update','RECOVERABLE','shopify','delivery-c',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-wrong-tenant',NULL);
   RAISE EXCEPTION 'foreign tenant receipt accepted';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'CANONICAL_EVENT_ACTIVE_WEBHOOK_CONNECTION_REQUIRED' THEN RAISE; END IF;
 END;
 SELECT event_id INTO other_id FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000023','checkouts/update','RECOVERABLE','shopify','delivery-c',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
 IF other_id IS NULL OR other_id=first_id THEN RAISE EXCEPTION 'different tenant shared canonical id'; END IF;
 UPDATE henvalt.shopify_connections SET active=false WHERE id='00000000-0000-4000-8000-000000000011';
 BEGIN
   PERFORM * FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000021','checkouts/update','RECOVERABLE','shopify','delivery-a',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
   RAISE EXCEPTION 'disconnected store retry accepted';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'CANONICAL_EVENT_ACTIVE_WEBHOOK_CONNECTION_REQUIRED' THEN RAISE; END IF;
 END;
 IF has_function_privilege('anon','henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid)','EXECUTE') OR
    has_function_privilege('authenticated','henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid)','EXECUTE') OR
    NOT has_function_privilege('service_role','henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid)','EXECUTE') THEN
   RAISE EXCEPTION 'canonical RPC grant boundary failed';
 END IF;
 RAISE NOTICE 'PASS tenant isolation, conflicting identity and payload rejection, disconnected retry rejection, and grants';
END $$;
