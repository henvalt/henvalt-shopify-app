-- Exercise actual ingress, canonical, projection, attribution and ledger RPCs.
CREATE FUNCTION fixture.order_payload(p_ref text,p_store text,p_value numeric,p_token text,p_financial text DEFAULT 'paid',p_test boolean DEFAULT false)
RETURNS jsonb LANGUAGE sql AS $fn$
 SELECT jsonb_build_object('id',p_ref,'created_at',now()-interval '1 hour','updated_at',now(),
  'customer',jsonb_build_object('id',p_store||'-customer'),'checkout_id',p_store||'-checkout',
  'financial_status',p_financial,'current_total_price',p_value,'currency','USD','henvalt_tracking_token',p_token,'test',p_test)
$fn$;
CREATE FUNCTION fixture.ingest(p_shop text,p_delivery text,p_payload jsonb,p_topic text DEFAULT 'orders/paid',p_valid boolean DEFAULT true)
RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE raw text; signature text; r record; event uuid; dup boolean;
BEGIN
 raw:=encode(convert_to(p_payload::text,'UTF8'),'base64');
 signature:=CASE WHEN p_valid THEN encode(extensions.hmac(convert_to(p_payload::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64') ELSE 'invalid' END;
 SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1(p_shop,p_topic,p_delivery,signature,raw,p_payload,'{}');
 IF NOT p_valid THEN
   IF r.http_status<>401 THEN RAISE EXCEPTION 'invalid HMAC was accepted'; END IF;
   RETURN NULL;
 END IF;
 IF r.http_status<>200 THEN RAISE EXCEPTION 'receipt rejected %',r.http_status; END IF;
 SELECT event_id,is_duplicate INTO event,dup FROM henvalt.upsert_canonical_event(r.tenant_id,r.webhook_id,p_topic,'CONVERSION','shopify',p_delivery,NULL,NULL,NULL,NULL,now(),NULL,NULL,p_payload,'{}','fixture:'||p_shop||':'||p_delivery,NULL);
 RETURN event;
END;
$fn$;
-- Roll back extra cases so the original acceptance totals stay unchanged.
BEGIN;
DO $$
DECLARE o uuid; a uuid; p jsonb; row_a henvalt.order_attributions%ROWTYPE;
BEGIN
 -- A click outside the causal interval must not confirm.
 UPDATE henvalt.audit_log SET created_at=now()-interval '4 hours' WHERE entity_id=fixture.id(81);
 p:=fixture.order_payload('causal-order','a',100,repeat('a',48));
 o:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','causal-receipt',p));
 a:=henvalt.evaluate_order_attribution(o);
 IF EXISTS(SELECT 1 FROM henvalt.order_attributions WHERE id=a AND (attribution_confidence='CONFIRMED' OR attributed_value<>0)) THEN RAISE EXCEPTION 'pre-send click confirmed'; END IF;
 BEGIN
  UPDATE henvalt.order_attributions SET attribution_confidence='CONFIRMED',attributed_value=100,tracking_token_matched=true,metadata=jsonb_build_object('tracking_token_id',fixture.id(81)),recovery_id=fixture.id(51),opportunity_id=fixture.id(41),matched_intervention_id=fixture.id(61) WHERE id=a;
  RAISE EXCEPTION 'direct attribution write bypassed proof';
 EXCEPTION WHEN check_violation THEN NULL; END;
 BEGIN
  INSERT INTO henvalt.revenue_ledger(tenant_id,shopify_connection_id,order_id,opportunity_id,recovery_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable)
   VALUES(fixture.id(1),fixture.id(11),o,fixture.id(41),fixture.id(51),a,'RECOVERY',100,'USD','CONFIRMED',true);
  RAISE EXCEPTION 'direct ledger write bypassed proof';
 EXCEPTION WHEN check_violation THEN NULL; END;
 UPDATE henvalt.audit_log SET created_at=now() WHERE entity_id=fixture.id(81);
 PERFORM henvalt.evaluate_order_attribution(o);
 IF EXISTS(SELECT 1 FROM henvalt.order_attributions WHERE id=a AND attribution_confidence='CONFIRMED') THEN RAISE EXCEPTION 'post-order click confirmed'; END IF;
 INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,created_at) VALUES
 (fixture.id(1),'recovery_link_clicked','tracking_token',fixture.id(81),now()-interval '3 hours'),
 (fixture.id(1),'recovery_link_clicked','tracking_token',fixture.id(81),now()-interval '90 minutes');
 UPDATE henvalt.delivery_requests SET recovery_id=fixture.id(52) WHERE id=fixture.id(71);
 PERFORM henvalt.evaluate_order_attribution(o);
 IF EXISTS(SELECT 1 FROM henvalt.order_attributions WHERE id=a AND attribution_confidence='CONFIRMED') THEN RAISE EXCEPTION 'wrong delivery parent confirmed'; END IF;
 UPDATE henvalt.delivery_requests SET recovery_id=fixture.id(51) WHERE id=fixture.id(71);
 PERFORM henvalt.evaluate_order_attribution(o);
 IF NOT EXISTS(SELECT 1 FROM henvalt.order_attributions WHERE id=a AND attribution_confidence='CONFIRMED' AND attributed_value=100) THEN RAISE EXCEPTION 'valid click hidden behind earlier invalid click'; END IF;
 BEGIN UPDATE henvalt.order_attributions SET attributed_value=999 WHERE id=a; RAISE EXCEPTION 'forged amount accepted'; EXCEPTION WHEN check_violation THEN NULL; END;
 IF henvalt.post_recovery_to_ledger(a) IS NULL THEN RAISE EXCEPTION 'valid ledger denied'; END IF;
 BEGIN UPDATE henvalt.revenue_ledger SET amount=999 WHERE attribution_id=a; RAISE EXCEPTION 'forged ledger amount accepted'; EXCEPTION WHEN check_violation THEN NULL; END;
 RAISE NOTICE 'PASS strict click interval, exact delivery parents, direct attribution and ledger write denial, valid later click';
END $$;
ROLLBACK;
DO $$
DECLARE e uuid; a uuid; b uuid; org uuid; at_a uuid; at_b uuid; l_a uuid; l_b uuid; l uuid; p jsonb; old jsonb; q jsonb;
BEGIN
 p:=fixture.order_payload('paid-a','a',100,repeat('a',48));
 IF fixture.ingest('fixture-a.myshopify.com','bad-signature',p,'orders/paid',false) IS NOT NULL THEN RAISE EXCEPTION 'bad HMAC persisted'; END IF;
 IF EXISTS(SELECT 1 FROM henvalt.webhook_events WHERE source_event_id='bad-signature') THEN RAISE EXCEPTION 'invalid HMAC receipt exists'; END IF;
 e:=fixture.ingest('fixture-a.myshopify.com','receipt-a',p);
 IF fixture.ingest('fixture-a.myshopify.com','receipt-a',p) IS DISTINCT FROM e THEN RAISE EXCEPTION 'duplicate webhook changed canonical event'; END IF;
 a:=henvalt.project_order_from_event(e);
 IF henvalt.project_order_from_event(e) IS DISTINCT FROM a THEN RAISE EXCEPTION 'duplicate order projection'; END IF;
 at_a:=henvalt.evaluate_order_attribution(a);
 l_a:=henvalt.post_recovery_to_ledger(at_a);
 IF l_a IS NULL OR henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(a)) IS DISTINCT FROM l_a THEN RAISE EXCEPTION 'confirmed A ledger failed'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.revenue_ledger WHERE id=l_a AND shopify_connection_id=fixture.id(11) AND amount=100 AND billable) THEN RAISE EXCEPTION 'A ledger scope/value wrong'; END IF;
 b:=henvalt.project_order_from_event(fixture.ingest('fixture-b.myshopify.com','receipt-b',fixture.order_payload('paid-b','b',200,repeat('b',48))));
 at_b:=henvalt.evaluate_order_attribution(b);l_b:=henvalt.post_recovery_to_ledger(at_b);
 IF l_b IS NULL OR NOT EXISTS(SELECT 1 FROM henvalt.revenue_ledger WHERE id=l_b AND shopify_connection_id=fixture.id(12) AND amount=200) THEN RAISE EXCEPTION 'B ledger failed'; END IF;
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','organic',fixture.order_payload('organic-a','a',100,NULL)));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'organic order entered ledger'; END IF;
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-b.myshopify.com','foreign-token',fixture.order_payload('foreign-b','b',500,repeat('a',48))));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'foreign token entered ledger'; END IF;
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','reused-token',fixture.order_payload('reused-a','a',500,repeat('a',48))));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'reused token entered ledger'; END IF;
 -- A later signed update cannot replace the original token and free it for reuse.
 old:=p||jsonb_build_object('updated_at',clock_timestamp(),'henvalt_tracking_token',repeat('d',48));
 PERFORM henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','token-change-a',old,'orders/updated'));
 IF NOT EXISTS(SELECT 1 FROM henvalt.orders WHERE id=a AND tracking_token=repeat('a',48) AND metadata->>'identity_conflict'='true') THEN RAISE EXCEPTION 'original evidence was overwritten'; END IF;
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','reused-token-after-update',fixture.order_payload('reused-after-update','a',500,repeat('a',48))));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'token reuse after update entered ledger'; END IF;
 old:=fixture.order_payload('conflicting-identity','a',500,repeat('a',48))||jsonb_build_object('customer',jsonb_build_object('id','unresolved-customer'));
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','wrong-identity-a',old));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'unresolved customer entered ledger'; END IF;
 org:=henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','synthetic-order',fixture.order_payload('test-a','a',500,repeat('a',48),'paid',true)));
 IF henvalt.post_recovery_to_ledger(henvalt.evaluate_order_attribution(org)) IS NOT NULL THEN RAISE EXCEPTION 'synthetic order entered ledger'; END IF;
 old:=p||jsonb_build_object('updated_at',now()-interval '30 minutes','financial_status','pending','current_total_price',25);
 IF henvalt.project_order_from_event(fixture.ingest('fixture-a.myshopify.com','late-a',old,'orders/create')) IS DISTINCT FROM a THEN RAISE EXCEPTION 'late event changed order ID'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.orders WHERE id=a AND financial_status='paid' AND total_value=100) THEN RAISE EXCEPTION 'late event overwrote paid order'; END IF;
 q:=henvalt.control_plane_dashboard_summary('fixture-a.myshopify.com',now()-interval '1 day',now());
 IF (q#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 100::numeric THEN RAISE EXCEPTION 'wrong A dashboard revenue'; END IF;
 q:=henvalt.control_plane_dashboard_summary('fixture-b.myshopify.com',now()-interval '1 day',now());
 IF (q#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 200::numeric THEN RAISE EXCEPTION 'wrong B dashboard revenue'; END IF;
 e:=fixture.ingest('fixture-a.myshopify.com','queued-before-disconnect',fixture.order_payload('queued-a','a',100,repeat('a',48)));
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
 BEGIN
   PERFORM henvalt.project_order_from_event(e);
   RAISE EXCEPTION 'disconnected order accepted';
 EXCEPTION WHEN check_violation THEN NULL; END;
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(13);
 e:=fixture.ingest('fixture-c.myshopify.com','collision-c',fixture.order_payload('paid-a','c',900,repeat('a',48)));
 BEGIN
   PERFORM henvalt.project_order_from_event(e);
   RAISE EXCEPTION 'order was adopted by different connection';
 EXCEPTION WHEN check_violation THEN NULL; END;
 IF (SELECT count(*) FROM henvalt.revenue_ledger WHERE entry_type='RECOVERY')<>2 THEN RAISE EXCEPTION 'unexpected recovery rows'; END IF;
 RAISE NOTICE 'PASS HMAC rejection, duplicate receipt/canonical/order/ledger, independent A/B recovery, organic/cross-store/reused token/synthetic denial, late event, disconnect and connection switch';
END $$;
