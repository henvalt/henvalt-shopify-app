-- The offers are synthetic fixture-only documents, not real legal terms.
-- New orders use the real receipt and attribution path from the preceding suite.
CREATE FUNCTION fixture.new_confirmed_recovery(p_store text,p_ref text,p_value numeric,p_currency text DEFAULT 'USD',p_test boolean DEFAULT false)
RETURNS uuid LANGUAGE plpgsql AS $fn$
DECLARE t uuid; c uuid; customer uuid; checkout uuid; op uuid:=gen_random_uuid(); seq uuid:=gen_random_uuid();
 ri uuid:=gen_random_uuid(); dr uuid:=gen_random_uuid(); tt uuid:=gen_random_uuid(); token text;
 p jsonb; o uuid; a uuid; ordered timestamptz;
BEGIN
 IF p_store='a' THEN t:=fixture.id(1);c:=fixture.id(11);customer:=fixture.id(21);checkout:=fixture.id(31);
 ELSE t:=fixture.id(2);c:=fixture.id(12);customer:=fixture.id(22);checkout:=fixture.id(32); END IF;
 token:=encode(extensions.digest(p_ref,'sha256'),'hex');
 INSERT INTO henvalt.opportunities(id,tenant_id,shopify_connection_id,customer_id,checkout_id,opportunity_type,status,value_at_risk,currency,created_at,expires_at)
  VALUES(op,t,c,customer,checkout,'ABANDONED_CHECKOUT','ELIGIBLE',p_value,p_currency,clock_timestamp()-interval '3 hours',clock_timestamp()+interval '1 day');
 INSERT INTO henvalt.recovery_sequences(id,tenant_id,shopify_connection_id,opportunity_id,status) VALUES(seq,t,c,op,'ACTIVE');
 INSERT INTO henvalt.recovery_interventions(id,tenant_id,shopify_connection_id,opportunity_id,sequence_id,status,created_at,sent_at)
  VALUES(ri,t,c,op,seq,'SENT',clock_timestamp()-interval '2 hours',clock_timestamp()-interval '2 hours');
 INSERT INTO henvalt.delivery_requests(id,tenant_id,shopify_connection_id,intervention_id,opportunity_id,recovery_id,status,created_at)
  VALUES(dr,t,c,ri,op,seq,'ACCEPTED',clock_timestamp()-interval '2 hours');
 INSERT INTO henvalt.tracking_tokens VALUES(tt,t,ri,token,clock_timestamp()-interval '2 hours',clock_timestamp()+interval '1 day');
 INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,created_at)
  VALUES(t,'recovery_link_clicked','tracking_token',tt,clock_timestamp()-interval '90 minutes');
 ordered:=clock_timestamp();
 p:=fixture.order_payload(p_ref,p_store,p_value,token,'paid',p_test)||jsonb_build_object('created_at',ordered,'updated_at',ordered,'currency',p_currency);
 o:=henvalt.project_order_from_event(fixture.ingest('fixture-'||p_store||'.myshopify.com','receipt-'||p_ref,p));
 a:=henvalt.evaluate_order_attribution(o);
 RETURN henvalt.post_recovery_to_ledger(a);
END;
$fn$;
CREATE TABLE fixture.pending_reservation(ledger_id uuid PRIMARY KEY,expected_fee numeric);
DO $$
DECLARE old_l uuid; a_offer uuid; b_offer uuid; a_new uuid; l uuid; m uuid; p jsonb; pending uuid;
BEGIN
 SELECT rl.id INTO old_l FROM henvalt.revenue_ledger rl JOIN henvalt.orders o ON o.id=rl.order_id WHERE o.shopify_order_id='paid-a';
 IF old_l IS NULL OR henvalt.measure_billing_entry(old_l,NULL) IS NOT NULL THEN RAISE EXCEPTION 'fee without agreement'; END IF;
 IF EXISTS(SELECT 1 FROM henvalt.performance_agreements) THEN RAISE EXCEPTION 'agreement unexpectedly seeded'; END IF;
 a_offer:=henvalt.offer_performance_agreement(fixture.id(11),'fixture-v1','https://terms.example.invalid/fixture-v1',repeat('a',64));
 b_offer:=henvalt.offer_performance_agreement(fixture.id(12),'fixture-v1','https://terms.example.invalid/fixture-v1',repeat('b',64));
 IF henvalt.offer_performance_agreement(fixture.id(11),'fixture-v1','https://terms.example.invalid/fixture-v1',repeat('a',64)) IS DISTINCT FROM a_offer THEN RAISE EXCEPTION 'offer idempotency failed'; END IF;
 PERFORM set_config('request.jwt.claim.sub',fixture.id(103)::text,true);
 BEGIN PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_offer,'fixture-v1',repeat('a',64)); RAISE EXCEPTION 'non-owner acceptance'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',fixture.id(101)::text,true);
 BEGIN PERFORM henvalt.accept_performance_agreement(fixture.id(12),b_offer,'fixture-v1',repeat('b',64)); RAISE EXCEPTION 'foreign connection acceptance'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_offer,'wrong-version',repeat('a',64)); RAISE EXCEPTION 'wrong version accepted'; EXCEPTION WHEN check_violation THEN NULL; END;
 BEGIN PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_offer,'fixture-v1',repeat('x',64)); RAISE EXCEPTION 'wrong digest accepted'; EXCEPTION WHEN check_violation THEN NULL; END;
 p:=henvalt.accept_performance_agreement(fixture.id(11),a_offer,'fixture-v1',repeat('a',64));
 IF p#>>'{accepted,id}' IS DISTINCT FROM a_offer::text OR p#>>'{accepted,billingEligible}' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'owner acceptance missing'; END IF;
 PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_offer,'fixture-v1',repeat('a',64));
 IF (SELECT count(*) FROM henvalt.audit_log WHERE event_name='PERFORMANCE_AGREEMENT_ACCEPTED' AND entity_id=a_offer)<>1 THEN RAISE EXCEPTION 'acceptance audit duplicate'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.performance_agreements WHERE id=a_offer AND accepted_by=fixture.id(101) AND effective_at=accepted_at AND status='ACCEPTED' AND henvalt_percentage=10) THEN RAISE EXCEPTION 'acceptance evidence incorrect'; END IF;
 BEGIN UPDATE henvalt.performance_agreements SET accepted_by=fixture.id(103) WHERE id=a_offer; RAISE EXCEPTION 'acceptance actor mutable'; EXCEPTION WHEN check_violation THEN NULL; END;
 BEGIN UPDATE henvalt.performance_agreements SET henvalt_percentage=99 WHERE id=a_offer; RAISE EXCEPTION 'accepted percentage mutable'; EXCEPTION WHEN check_violation THEN NULL; END;
 BEGIN DELETE FROM henvalt.performance_agreements WHERE id=a_offer; RAISE EXCEPTION 'acceptance history deleted'; EXCEPTION WHEN check_violation THEN NULL; END;
 IF henvalt.measure_billing_entry(old_l,NULL) IS NOT NULL THEN RAISE EXCEPTION 'retroactive fee'; END IF;
 l:=fixture.new_confirmed_recovery('a','new-fee-a',150);
 IF l IS NULL OR henvalt.measure_billing_entry(l,99) IS NOT NULL THEN RAISE EXCEPTION 'caller-controlled percentage'; END IF;
 m:=henvalt.measure_billing_entry(l,NULL);
 IF m IS NULL OR henvalt.measure_billing_entry(l,NULL) IS DISTINCT FROM m THEN RAISE EXCEPTION 'fee reservation not idempotent'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.billing_measurements WHERE id=m AND shopify_connection_id=fixture.id(11) AND performance_agreement_id=a_offer AND henvalt_fee=15 AND recovered_revenue=150 AND currency='USD') THEN RAISE EXCEPTION 'wrong A fee'; END IF;
 BEGIN
  UPDATE henvalt.billing_measurements SET henvalt_fee=1 WHERE id=m;
  RAISE EXCEPTION 'financial reservation mutable';
 EXCEPTION WHEN check_violation THEN NULL; END;
 l:=fixture.new_confirmed_recovery('a','wrong-currency-a',100,'EUR');
 IF l IS NULL OR henvalt.measure_billing_entry(l,NULL) IS NOT NULL THEN RAISE EXCEPTION 'currency mismatch billed'; END IF;
 IF fixture.new_confirmed_recovery('a','test-flag-a',100,'USD',true) IS NOT NULL THEN RAISE EXCEPTION 'synthetic order ledger'; END IF;
 UPDATE henvalt.billing_accounts SET henvalt_percentage=15 WHERE tenant_id=fixture.id(1);
 IF NOT EXISTS(SELECT 1 FROM henvalt.performance_agreements WHERE id=a_offer AND status='TERMINATED') THEN RAISE EXCEPTION 'rate change did not terminate agreement'; END IF;
 l:=fixture.new_confirmed_recovery('a','new-rate-pending',100);
 IF henvalt.measure_billing_entry(l,NULL) IS NOT NULL THEN RAISE EXCEPTION 'changed rate billed without acceptance'; END IF;
 a_new:=henvalt.offer_performance_agreement(fixture.id(11),'fixture-v2','https://terms.example.invalid/fixture-v2',repeat('c',64));
 PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_new,'fixture-v2',repeat('c',64));
 IF henvalt.measure_billing_entry(l,NULL) IS NOT NULL THEN RAISE EXCEPTION 'new agreement retroactively billed'; END IF;
 l:=fixture.new_confirmed_recovery('a','new-rate-accepted',100);
 m:=henvalt.measure_billing_entry(l,NULL);
 IF m IS NULL OR NOT EXISTS(SELECT 1 FROM henvalt.billing_measurements WHERE id=m AND performance_agreement_id=a_new AND henvalt_fee=15) THEN RAISE EXCEPTION 'new accepted rate not used'; END IF;
 pending:=fixture.new_confirmed_recovery('a','pending-before-disconnect',100);
 PERFORM set_config('request.jwt.claim.sub',fixture.id(103)::text,true);
 BEGIN PERFORM henvalt.withdraw_performance_agreement(fixture.id(11),a_new,'fixture-v2',repeat('c',64)); RAISE EXCEPTION 'non-owner withdrawal'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',fixture.id(101)::text,true);
 BEGIN PERFORM henvalt.withdraw_performance_agreement(fixture.id(12),b_offer,'fixture-v1',repeat('b',64)); RAISE EXCEPTION 'cross-store withdrawal'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM henvalt.withdraw_performance_agreement(fixture.id(11),a_new,'fixture-v2',repeat('c',64));
 PERFORM henvalt.withdraw_performance_agreement(fixture.id(11),a_new,'fixture-v2',repeat('c',64));
 IF NOT EXISTS(SELECT 1 FROM henvalt.performance_agreements WHERE id=a_new AND accepted_by=fixture.id(101) AND status='TERMINATED' AND termination_reason='merchant_withdrawal') THEN RAISE EXCEPTION 'withdrawal lost acceptance evidence'; END IF;
 IF (SELECT count(*) FROM henvalt.audit_log WHERE entity_id=a_new AND event_name='PERFORMANCE_AGREEMENT_WITHDRAWN')<>1 THEN RAISE EXCEPTION 'withdrawal audit duplicate'; END IF;
 IF henvalt.measure_billing_entry(pending,NULL) IS NOT NULL THEN RAISE EXCEPTION 'fee reserved after withdrawal'; END IF;
 IF (SELECT settings#>>'{henvalt_app,recoveryEnabled}' FROM henvalt.tenants WHERE id=fixture.id(1)) IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'recovery not stopped'; END IF;
 BEGIN PERFORM henvalt.accept_performance_agreement(fixture.id(11),a_new,'fixture-v2',repeat('c',64)); RAISE EXCEPTION 'withdrawn version resurrected'; EXCEPTION WHEN check_violation THEN NULL; END;
 RAISE NOTICE 'PASS owner-only withdrawal, immutable historical acceptance, no new fees and recovery stopped';
 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
 IF NOT EXISTS(SELECT 1 FROM henvalt.performance_agreements WHERE id=a_new AND status='TERMINATED') THEN RAISE EXCEPTION 'disconnect did not terminate'; END IF;
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
 IF henvalt.measure_billing_entry(pending,NULL) IS NOT NULL THEN RAISE EXCEPTION 'reconnect inherited agreement'; END IF;
 PERFORM set_config('request.jwt.claim.sub',fixture.id(102)::text,true);
 PERFORM henvalt.accept_performance_agreement(fixture.id(12),b_offer,'fixture-v1',repeat('b',64));
 l:=fixture.new_confirmed_recovery('b','new-fee-b',200);
 m:=henvalt.measure_billing_entry(l,NULL);
 IF m IS NULL OR NOT EXISTS(SELECT 1 FROM henvalt.billing_measurements WHERE id=m AND shopify_connection_id=fixture.id(12) AND performance_agreement_id=b_offer AND henvalt_fee=25) THEN RAISE EXCEPTION 'wrong B fee'; END IF;
 IF (henvalt.merchant_performance_agreement(fixture.id(12))#>>'{accepted,id}') IS DISTINCT FROM b_offer::text THEN RAISE EXCEPTION 'B agreement scope'; END IF;
 BEGIN PERFORM henvalt.merchant_performance_agreement(fixture.id(11)); RAISE EXCEPTION 'foreign agreement read'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 IF (henvalt.control_plane_claim_billing_usage('fixture-b.myshopify.com')->>'available') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'live charge claimed'; END IF;
 IF EXISTS(SELECT 1 FROM henvalt.billing_usage_charges) THEN RAISE EXCEPTION 'charge created'; END IF;
 INSERT INTO fixture.pending_reservation VALUES(fixture.new_confirmed_recovery('b','concurrent-fee-b',80),10);
 IF has_function_privilege('anon','henvalt.accept_performance_agreement(uuid,uuid,text,text)','EXECUTE')
 OR NOT has_function_privilege('authenticated','henvalt.accept_performance_agreement(uuid,uuid,text,text)','EXECUTE')
 OR has_function_privilege('authenticated','henvalt.measure_billing_entry(uuid,numeric)','EXECUTE')
 OR has_table_privilege('authenticated','henvalt.performance_agreements','INSERT') THEN RAISE EXCEPTION 'commercial grants unsafe'; END IF;
 RAISE NOTICE 'PASS agreement identity, version/digest, owner-only acceptance, immutable evidence, no retroactive/foreign/synthetic fees, agreement rate, currency, disconnect, separate store reservation and no charge';
END $$;

-- Existing adjustment writer is an explicit fixture seam: exercise the real
-- measurement/credit boundary, not a live Shopify refund or a charge request.
BEGIN;
DO $$
DECLARE original henvalt.revenue_ledger%ROWTYPE; fee henvalt.billing_measurements%ROWTYPE; adj uuid; excessive uuid; credit uuid; final_credit uuid;
BEGIN
 SELECT rl.* INTO original FROM henvalt.revenue_ledger rl JOIN henvalt.orders o ON o.id=rl.order_id WHERE o.shopify_order_id='new-fee-a';
 SELECT * INTO fee FROM henvalt.billing_measurements WHERE ledger_entry_id=original.id;
 IF NOT FOUND OR fee.henvalt_fee<>15 THEN RAISE EXCEPTION 'missing original fee'; END IF;
 INSERT INTO henvalt.revenue_ledger(tenant_id,shopify_connection_id,order_id,opportunity_id,recovery_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable,metadata)
 VALUES(original.tenant_id,original.shopify_connection_id,original.order_id,original.opportunity_id,original.recovery_id,original.attribution_id,'ADJUSTMENT',-30,original.currency,'CONFIRMED',true,'{"source_event_id":"fixture-refund-1"}') RETURNING id INTO adj;
 credit:=henvalt.measure_billing_entry(adj,NULL);
 IF credit IS NULL OR henvalt.measure_billing_entry(adj,NULL) IS DISTINCT FROM credit THEN RAISE EXCEPTION 'refund credit duplicate or missing'; END IF;
 IF NOT EXISTS(SELECT 1 FROM henvalt.billing_measurements WHERE id=credit AND performance_agreement_id=fee.performance_agreement_id AND henvalt_percentage=10 AND henvalt_fee=-3 AND shopify_connection_id=original.shopify_connection_id) THEN RAISE EXCEPTION 'refund did not preserve original agreement/rate'; END IF;
 BEGIN
  INSERT INTO henvalt.revenue_ledger(tenant_id,shopify_connection_id,order_id,opportunity_id,recovery_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable,metadata)
  VALUES(original.tenant_id,original.shopify_connection_id,original.order_id,original.opportunity_id,original.recovery_id,original.attribution_id,'ADJUSTMENT',-30,original.currency,'CONFIRMED',true,'{"source_event_id":"fixture-refund-1"}');
  RAISE EXCEPTION 'duplicate adjustment source accepted';
 EXCEPTION WHEN unique_violation THEN NULL; END;
 INSERT INTO henvalt.revenue_ledger(tenant_id,shopify_connection_id,order_id,opportunity_id,recovery_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable,metadata)
 VALUES(original.tenant_id,original.shopify_connection_id,original.order_id,original.opportunity_id,original.recovery_id,original.attribution_id,'ADJUSTMENT',-130,original.currency,'CONFIRMED',true,'{"source_event_id":"fixture-overcredit"}') RETURNING id INTO excessive;
 IF henvalt.measure_billing_entry(excessive,NULL) IS NOT NULL THEN RAISE EXCEPTION 'credit exceeded original fee'; END IF;
 BEGIN
  INSERT INTO henvalt.billing_measurements(tenant_id,shopify_connection_id,performance_agreement_id,billing_period_id,ledger_entry_id,recovered_revenue,henvalt_percentage,henvalt_fee,currency,status)
  VALUES(original.tenant_id,original.shopify_connection_id,fee.performance_agreement_id,fee.billing_period_id,excessive,-130,10,-13,original.currency,'MEASURED');
  RAISE EXCEPTION 'direct overcredit accepted';
 EXCEPTION WHEN check_violation THEN NULL; END;
 INSERT INTO henvalt.revenue_ledger(tenant_id,shopify_connection_id,order_id,opportunity_id,recovery_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable,metadata)
 VALUES(original.tenant_id,original.shopify_connection_id,original.order_id,original.opportunity_id,original.recovery_id,original.attribution_id,'ADJUSTMENT',-120,original.currency,'CONFIRMED',true,'{"source_event_id":"fixture-final-refund"}') RETURNING id INTO final_credit;
 IF henvalt.measure_billing_entry(final_credit,NULL) IS NULL THEN RAISE EXCEPTION 'remaining valid refund denied'; END IF;
 BEGIN UPDATE henvalt.revenue_ledger SET amount=-31 WHERE id=adj; RAISE EXCEPTION 'reserved adjustment was mutable'; EXCEPTION WHEN check_violation THEN NULL; END;
 IF (SELECT sum(bm.henvalt_fee) FROM henvalt.billing_measurements bm WHERE bm.ledger_entry_id IN (adj,final_credit))<>-15 THEN RAISE EXCEPTION 'refund total wrong'; END IF;
 IF EXISTS(SELECT 1 FROM henvalt.billing_usage_charges) THEN RAISE EXCEPTION 'charge created'; END IF;
 RAISE NOTICE 'PASS refund uses original agreement after termination, duplicate source and measurement denied, direct and RPC overcredit denied, full credit capped to original fee, reserved ledger immutable';
END $$;
ROLLBACK;
