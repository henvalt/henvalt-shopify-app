-- Run after the signed-order acceptance, using actual receipt/canonical rows.
-- Roll back synthetic state changes and newly inserted jobs.
BEGIN;
DO $$
DECLARE job uuid; lease uuid:=gen_random_uuid(); receipt uuid; event uuid; other_event uuid; order_a uuid; attribution_a uuid; foreign_order uuid; foreign_customer uuid:=gen_random_uuid(); unscoped_customer uuid:=gen_random_uuid(); r uuid; item record;
BEGIN
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
 SELECT id INTO order_a FROM henvalt.orders WHERE shopify_order_id='paid-a';
 SELECT id INTO attribution_a FROM henvalt.order_attributions WHERE order_id=order_a;
 SELECT id INTO foreign_order FROM henvalt.orders WHERE shopify_order_id='paid-b';
 SELECT id INTO receipt FROM henvalt.webhook_events WHERE source_event_id='receipt-a';
 SELECT id INTO event FROM henvalt.canonical_events WHERE webhook_event_id=receipt;
 SELECT ce.id INTO other_event FROM henvalt.canonical_events ce JOIN henvalt.webhook_events w ON w.id=ce.webhook_event_id WHERE w.source_event_id='late-a';
 IF receipt IS NULL OR event IS NULL OR other_event IS NULL OR order_a IS NULL OR attribution_a IS NULL OR foreign_order IS NULL THEN RAISE EXCEPTION 'fixture evidence missing'; END IF;
 INSERT INTO henvalt.background_jobs(tenant_id,job_type,payload,status,locked_by,locked_at,lease_id,lease_expires_at,idempotency_key)
 VALUES(fixture.id(1),'process_shopify_webhook',jsonb_build_object('webhook_id',receipt),'CLAIMED','fixture-scope-worker',clock_timestamp(),lease,clock_timestamp()+interval '1 minute','fixture-scope-job') RETURNING id INTO job;
 INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,shopify_customer_id,email)
 VALUES(foreign_customer,fixture.id(1),fixture.id(13),'foreign-fixture-customer','other@example.invalid'),
       (unscoped_customer,fixture.id(1),NULL,'unscoped-fixture-customer','unknown@example.invalid');
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'customers',fixture.id(21));
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'checkouts',fixture.id(31));
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'canonical_events',event);
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'opportunities',fixture.id(41));
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'recovery_sequences',fixture.id(51));
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'recovery_interventions',fixture.id(61));
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'orders',order_a);
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'order_attributions',attribution_a);
 -- Keep the root connection correct while corrupting a parent, then prove
 -- the actual replay guard rejects both direct and transitive ownership.
 UPDATE henvalt.checkouts SET customer_id=foreign_customer WHERE id=fixture.id(31);
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'checkouts',fixture.id(31)); RAISE EXCEPTION 'foreign checkout parent accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'recovery_sequences',fixture.id(51)); RAISE EXCEPTION 'transitive foreign checkout parent accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.checkouts SET customer_id=fixture.id(22) WHERE id=fixture.id(31);
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'opportunities',fixture.id(41)); RAISE EXCEPTION 'cross-tenant parent accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.checkouts SET customer_id=unscoped_customer WHERE id=fixture.id(31);
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'order_attributions',attribution_a); RAISE EXCEPTION 'unscoped transitive parent accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.checkouts SET customer_id=fixture.id(21) WHERE id=fixture.id(31);
 UPDATE henvalt.recovery_sequences SET opportunity_id=fixture.id(42) WHERE id=fixture.id(51);
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'recovery_interventions',fixture.id(61)); RAISE EXCEPTION 'foreign sequence opportunity accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.recovery_sequences SET opportunity_id=fixture.id(41) WHERE id=fixture.id(51);
 PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'order_attributions',attribution_a);
 RAISE NOTICE 'PASS root and recursive parent graph: foreign store, foreign tenant, unscoped parent, mismatched sequence rejected; restored graph accepted';
 -- Actual production wrapper, not a business-write stub.
 IF henvalt.project_order_from_event_fenced(job,'fixture-scope-worker',lease,event) IS DISTINCT FROM order_a THEN RAISE EXCEPTION 'authorized replay projection failed'; END IF;
 FOR item IN SELECT * FROM (VALUES ('customers',foreign_customer),('customers',unscoped_customer),('orders',foreign_order),('canonical_events',other_event)) v(tab,obj) LOOP
  BEGIN
   PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),item.tab,item.obj);
   RAISE EXCEPTION 'foreign/unscoped/wrong-receipt object accepted: %',item.tab;
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 END LOOP;
 BEGIN PERFORM henvalt.project_order_from_event_fenced(job,'fixture-scope-worker',lease,other_event); RAISE EXCEPTION 'wrong receipt projected'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN PERFORM henvalt.project_order_from_event_fenced(job,'fixture-scope-worker',gen_random_uuid(),event); RAISE EXCEPTION 'stale lease projected'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(13);
 BEGIN PERFORM henvalt.project_order_from_event_fenced(job,'fixture-scope-worker',lease,event); RAISE EXCEPTION 'disconnected receipt projected'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN PERFORM henvalt.assert_shopify_replay_object_tenant(job,'fixture-scope-worker',lease,fixture.id(1),'customers',NULL); RAISE EXCEPTION 'nullable argument bypassed disconnected scope'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 -- Worker must still be able to mark its exact receipt as failed.
 PERFORM henvalt.assert_shopify_replay_webhook_for_write(job,'fixture-scope-worker',lease,receipt);
 IF has_function_privilege('authenticated','henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid)','EXECUTE') OR has_function_privilege('anon','henvalt.assert_shopify_replay_object_tenant(uuid,text,uuid,uuid,text,uuid)','EXECUTE') THEN RAISE EXCEPTION 'guard exposed to client'; END IF;
 RAISE NOTICE 'PASS replay scope: all eight object types, actual order projection, same-tenant foreign and unscoped objects, wrong receipt, stale lease, disconnect/switch, failure-marker access preserved';
END $$;
ROLLBACK;
