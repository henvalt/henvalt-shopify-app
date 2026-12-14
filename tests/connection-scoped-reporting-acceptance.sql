SET TIME ZONE 'UTC';
DO $$
DECLARE s jsonb; r jsonb; v numeric;
BEGIN
 IF (SELECT count(*) FROM henvalt.revenue_ledger WHERE shopify_connection_id IS NULL) <> 2 THEN
   RAISE EXCEPTION 'ambiguous or cross-connection historical rows must remain unassigned';
 END IF;
 IF (SELECT shopify_connection_id FROM henvalt.revenue_ledger WHERE id=fixture.id(602)) IS DISTINCT FROM fixture.id(12) THEN
   RAISE EXCEPTION 'B historic ledger not bound to B';
 END IF;
 s:=henvalt.control_plane_dashboard_summary('fixture-a.myshopify.com','2026-12-01','2026-12-02');
 r:=henvalt.control_plane_revenue_series('fixture-a.myshopify.com','2026-12-01','2026-12-02','day');
 IF s->>'connectionId' IS DISTINCT FROM fixture.id(11)::text OR
    (s#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 90::numeric OR
    (s#>>'{metrics,recoveredOrders}')::numeric IS DISTINCT FROM 1::numeric OR
    (s#>>'{metrics,messagesSent}')::numeric IS DISTINCT FROM 1::numeric OR
    jsonb_array_length(s->'activity') IS DISTINCT FROM 1 OR
    (s#>>'{activity,0,amount}')::numeric IS DISTINCT FROM 90::numeric OR
    jsonb_array_length(s->'ledger') IS DISTINCT FROM 1 OR
    (s#>>'{ledger,0,billing,0,henvalt_fee}')::numeric IS DISTINCT FROM 10::numeric OR
    jsonb_array_length(s#>'{ledger,0,billing}') IS DISTINCT FROM 1 OR
    (SELECT (x->>'revenueRecovered')::numeric FROM jsonb_array_elements(s->'byEvent') x WHERE x->>'eventType'='abandoned_checkout') IS DISTINCT FROM 90::numeric OR
    (r->>'current_revenue')::numeric IS DISTINCT FROM 90::numeric THEN
   RAISE EXCEPTION 'A reporting isolation or contract failed: % %',s,r;
 END IF;
 SELECT sum((x->>'recovered_revenue')::numeric) INTO v FROM jsonb_array_elements(r->'series') x;
 IF v IS DISTINCT FROM 90::numeric THEN RAISE EXCEPTION 'series bucket sum differs'; END IF;
 RAISE NOTICE 'PASS A recovery, activity, adjustments, ledger, series, and billing isolation';

 s:=henvalt.control_plane_dashboard_summary('fixture-c.myshopify.com','2026-12-01','2026-12-02');
 IF (s#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 300::numeric THEN RAISE EXCEPTION 'cross-tenant report'; END IF;
 RAISE NOTICE 'PASS separate tenant isolation';

 BEGIN
   INSERT INTO henvalt.revenue_ledger(id,tenant_id,order_id,recovery_id,opportunity_id,attribution_id,entry_type,
    amount,currency,attribution_confidence,billable,billing_status,created_at,shopify_connection_id)
   VALUES(fixture.id(699),fixture.id(1),fixture.id(401),fixture.id(201),fixture.id(101),fixture.id(501),'RECOVERY',
    1,'USD','CONFIRMED',true,'PENDING','2026-12-01',fixture.id(12));
   RAISE EXCEPTION 'cross-connection write accepted';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'LEDGER_CONNECTION_PARENT_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
   INSERT INTO henvalt.revenue_ledger(id,tenant_id,order_id,recovery_id,opportunity_id,attribution_id,entry_type,
    amount,currency,attribution_confidence,billable,billing_status,created_at)
   VALUES(fixture.id(699),fixture.id(1),fixture.id(401),fixture.id(202),fixture.id(102),fixture.id(502),'RECOVERY',
    1,'USD','CONFIRMED',true,'PENDING','2026-12-01');
   RAISE EXCEPTION 'cross-connection lineage accepted';
 EXCEPTION WHEN check_violation THEN
   IF SQLERRM <> 'BILLABLE_LEDGER_CONNECTION_REQUIRED' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PASS explicit wrong connection and mismatched parents denied';

 UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(12);
 s:=henvalt.control_plane_dashboard_summary('fixture-b.myshopify.com','2026-12-01','2026-12-02');
 r:=henvalt.control_plane_revenue_series('fixture-b.myshopify.com','2026-12-01','2026-12-02','day');
 IF s->>'connectionId' IS DISTINCT FROM fixture.id(12)::text OR
    (s#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 20::numeric OR
    (r->>'current_revenue')::numeric IS DISTINCT FROM 20::numeric OR
    jsonb_array_length(s->'ledger') IS DISTINCT FROM 1 OR
    (s#>>'{ledger,0,billing,0,henvalt_fee}')::numeric IS DISTINCT FROM 2.5::numeric OR
    jsonb_array_length(s->'activity') IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'B inherited A report: %',s; END IF;
 IF henvalt.control_plane_dashboard_summary('fixture-a.myshopify.com','2026-12-01','2026-12-02') IS DISTINCT FROM '{"linked":false}'::jsonb THEN
   RAISE EXCEPTION 'stale shop request still linked';
 END IF;
 BEGIN
   PERFORM henvalt.control_plane_revenue_series('fixture-a.myshopify.com','2026-12-01','2026-12-02','day');
   RAISE EXCEPTION 'stale series request still linked';
 EXCEPTION WHEN raise_exception THEN
   IF SQLERRM <> 'active_shop_connection_required' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PASS A-to-B switch, disconnected and stale shop requests';
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
 IF henvalt.control_plane_dashboard_summary('fixture-b.myshopify.com','2026-12-01','2026-12-02') IS DISTINCT FROM '{"linked":false}'::jsonb THEN
   RAISE EXCEPTION 'ambiguous active connection did not fail closed';
 END IF;
 UPDATE henvalt.shopify_connections SET active=false WHERE tenant_id=fixture.id(1);
 IF henvalt.control_plane_dashboard_summary('fixture-b.myshopify.com','2026-12-01','2026-12-02') IS DISTINCT FROM '{"linked":false}'::jsonb THEN
   RAISE EXCEPTION 'disconnected shop still linked';
 END IF;
 UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(14);
 s:=henvalt.control_plane_dashboard_summary('fixture-empty.myshopify.com','2026-12-01','2026-12-02');
 r:=henvalt.control_plane_revenue_series('fixture-empty.myshopify.com','2026-12-01','2026-12-02','day');
 IF (s#>>'{metrics,revenueRecovered}')::numeric IS DISTINCT FROM 0::numeric OR
    jsonb_array_length(s->'activity') IS DISTINCT FROM 0 OR jsonb_array_length(s->'ledger') IS DISTINCT FROM 0 OR
    (r->>'current_revenue')::numeric IS DISTINCT FROM 0::numeric THEN RAISE EXCEPTION 'empty store inherited records'; END IF;
 IF henvalt.control_plane_dashboard_summary('missing.myshopify.com','2026-12-01','2026-12-02') IS DISTINCT FROM '{"linked":false}'::jsonb THEN
   RAISE EXCEPTION 'unlinked store returned data';
 END IF;
 RAISE NOTICE 'PASS ambiguous, disconnected, empty and unlinked store isolation';

 IF has_function_privilege('anon','henvalt.reporting_ledger_connection(uuid,uuid,uuid,uuid,uuid)','EXECUTE')
 OR has_function_privilege('authenticated','henvalt.reporting_attribution_connection(uuid,uuid,uuid,uuid,uuid)','EXECUTE')
 OR has_function_privilege('service_role','henvalt.reporting_ledger_connection(uuid,uuid,uuid,uuid,uuid)','EXECUTE') THEN
   RAISE EXCEPTION 'private helper executable by client or service role';
 END IF;
END $$;
SET ROLE service_role;
SELECT henvalt.control_plane_dashboard_summary('fixture-empty.myshopify.com','2026-12-01','2026-12-02')->>'linked' AS service_role_summary;
RESET ROLE;
