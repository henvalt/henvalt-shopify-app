-- Disposable fixture only. Schema slice matches the inspected staging reporting columns
-- plus the attribution connection column and invariant from PR #35/#37.
-- This is not a full Supabase schema restore.
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
CREATE SCHEMA henvalt;
CREATE SCHEMA fixture;
GRANT USAGE ON SCHEMA henvalt TO anon, authenticated, service_role;
SET TIME ZONE 'UTC';
CREATE FUNCTION fixture.id(n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('00000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid
$$;
CREATE TABLE henvalt.tenants(id uuid PRIMARY KEY,status text NOT NULL,default_currency character(3));
CREATE TABLE henvalt.shopify_connections(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shop_domain text UNIQUE NOT NULL,active boolean NOT NULL);
CREATE TABLE henvalt.opportunities(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id),opportunity_type text NOT NULL,status text NOT NULL,
 currency character(3),created_at timestamptz NOT NULL,updated_at timestamptz NOT NULL);
CREATE TABLE henvalt.recovery_sequences(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id),opportunity_id uuid REFERENCES henvalt.opportunities(id));
CREATE TABLE henvalt.recovery_interventions(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id),sequence_id uuid REFERENCES henvalt.recovery_sequences(id),
 opportunity_id uuid REFERENCES henvalt.opportunities(id),status text NOT NULL,sent_at timestamptz,delivered_at timestamptz,
 created_at timestamptz NOT NULL,updated_at timestamptz NOT NULL);
CREATE TABLE henvalt.orders(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id),shopify_order_id text,order_number text,total_value numeric);
CREATE TABLE henvalt.order_attributions(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 order_id uuid NOT NULL REFERENCES henvalt.orders(id),recovery_id uuid REFERENCES henvalt.recovery_sequences(id),
 opportunity_id uuid REFERENCES henvalt.opportunities(id),matched_intervention_id uuid REFERENCES henvalt.recovery_interventions(id),
 attribution_confidence text NOT NULL,attribution_method text,attributed_value numeric,evaluated_at timestamptz NOT NULL,
 metadata jsonb DEFAULT '{}'::jsonb,shopify_connection_id uuid REFERENCES henvalt.shopify_connections(id),
 UNIQUE(tenant_id,order_id),CHECK(coalesce(attributed_value,0)=0 OR
 (shopify_connection_id IS NOT NULL AND attribution_confidence='CONFIRMED')));
CREATE TABLE henvalt.revenue_ledger(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 order_id uuid REFERENCES henvalt.orders(id),recovery_id uuid REFERENCES henvalt.recovery_sequences(id),
 opportunity_id uuid REFERENCES henvalt.opportunities(id),attribution_id uuid REFERENCES henvalt.order_attributions(id),
 entry_type text NOT NULL,amount numeric NOT NULL,currency character(3),attribution_confidence text,billable boolean NOT NULL,
 billing_status text,created_at timestamptz NOT NULL,metadata jsonb DEFAULT '{}'::jsonb);
CREATE TABLE henvalt.billing_measurements(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 ledger_entry_id uuid REFERENCES henvalt.revenue_ledger(id),henvalt_percentage numeric,henvalt_fee numeric,status text,created_at timestamptz NOT NULL);
ALTER TABLE henvalt.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE henvalt.order_attributions ENABLE ROW LEVEL SECURITY;
ALTER TABLE henvalt.revenue_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE henvalt.billing_measurements ENABLE ROW LEVEL SECURITY;

INSERT INTO henvalt.tenants VALUES(fixture.id(1),'ACTIVE','USD'),(fixture.id(2),'ACTIVE','USD');
INSERT INTO henvalt.shopify_connections VALUES
 (fixture.id(11),fixture.id(1),'fixture-a.myshopify.com',true),
 (fixture.id(12),fixture.id(1),'fixture-b.myshopify.com',false),
 (fixture.id(13),fixture.id(2),'fixture-c.myshopify.com',true),
 (fixture.id(14),fixture.id(1),'fixture-empty.myshopify.com',false);
INSERT INTO henvalt.opportunities
 SELECT fixture.id(100+n),fixture.id(CASE WHEN n=3 THEN 2 ELSE 1 END),
 CASE WHEN n=4 THEN NULL ELSE fixture.id(10+n) END,'ABANDONED_CHECKOUT','RECOVERED','USD','2026-12-01','2026-12-01'
 FROM generate_series(1,4)n;
INSERT INTO henvalt.recovery_sequences
 SELECT fixture.id(200+n),tenant_id,shopify_connection_id,id
 FROM henvalt.opportunities CROSS JOIN LATERAL (SELECT CASE id WHEN fixture.id(101) THEN 1 WHEN fixture.id(102) THEN 2 WHEN fixture.id(103) THEN 3 ELSE 4 END n) q;
INSERT INTO henvalt.recovery_interventions
 SELECT fixture.id(300+n),tenant_id,shopify_connection_id,id,opportunity_id,'SENT','2026-12-01',NULL,'2026-12-01','2026-12-01'
 FROM henvalt.recovery_sequences CROSS JOIN LATERAL (SELECT CASE id WHEN fixture.id(201) THEN 1 WHEN fixture.id(202) THEN 2 WHEN fixture.id(203) THEN 3 ELSE 4 END n) q;
INSERT INTO henvalt.orders
 SELECT fixture.id(400+n),fixture.id(CASE WHEN n=3 THEN 2 ELSE 1 END),
 CASE WHEN n=4 THEN NULL WHEN n=5 THEN fixture.id(11) ELSE fixture.id(10+n) END,
 'fixture-order-'||n,'fixture-'||n,CASE n WHEN 1 THEN 100 WHEN 2 THEN 25 WHEN 3 THEN 300 ELSE 999 END
 FROM generate_series(1,5)n;
-- Historic bad lineage: order 405 belongs to A, but recovery belongs to B.
-- Order 404/attribution 504 has no proof, so it must stay unassigned.
INSERT INTO henvalt.order_attributions(id,tenant_id,order_id,recovery_id,opportunity_id,matched_intervention_id,
 attribution_confidence,attribution_method,attributed_value,evaluated_at,shopify_connection_id)
 VALUES
 (fixture.id(501),fixture.id(1),fixture.id(401),fixture.id(201),fixture.id(101),fixture.id(301),'CONFIRMED','fixture',100,'2026-12-01',fixture.id(11)),
 (fixture.id(502),fixture.id(1),fixture.id(402),fixture.id(202),fixture.id(102),fixture.id(302),'CONFIRMED','fixture',25,'2026-12-01',fixture.id(12)),
 (fixture.id(503),fixture.id(2),fixture.id(403),fixture.id(203),fixture.id(103),fixture.id(303),'CONFIRMED','fixture',300,'2026-12-01',fixture.id(13)),
 (fixture.id(504),fixture.id(1),fixture.id(404),fixture.id(204),fixture.id(104),fixture.id(304),'CONFIRMED','legacy',0,'2026-12-01',NULL),
 (fixture.id(505),fixture.id(1),fixture.id(405),fixture.id(202),fixture.id(102),fixture.id(302),'CONFIRMED','bad-lineage',0,'2026-12-01',fixture.id(11));
INSERT INTO henvalt.revenue_ledger(id,tenant_id,order_id,recovery_id,opportunity_id,attribution_id,entry_type,amount,
 currency,attribution_confidence,billable,billing_status,created_at)
 SELECT fixture.id(600+n),oa.tenant_id,oa.order_id,oa.recovery_id,oa.opportunity_id,oa.id,'RECOVERY',
 CASE n WHEN 1 THEN 100 WHEN 2 THEN 25 WHEN 3 THEN 300 WHEN 4 THEN 999 ELSE 777 END,'USD','CONFIRMED',true,'PENDING','2026-12-01'
 FROM generate_series(1,5)n JOIN henvalt.order_attributions oa ON oa.id=fixture.id(500+n);
INSERT INTO henvalt.revenue_ledger(id,tenant_id,order_id,recovery_id,opportunity_id,attribution_id,entry_type,amount,
 currency,attribution_confidence,billable,billing_status,created_at)
 SELECT fixture.id(610+n),oa.tenant_id,oa.order_id,oa.recovery_id,oa.opportunity_id,oa.id,'ADJUSTMENT',
 CASE n WHEN 1 THEN -10 ELSE -5 END,'USD','CONFIRMED',true,'PENDING','2026-12-02'
 FROM generate_series(1,2)n JOIN henvalt.order_attributions oa ON oa.id=fixture.id(500+n);
INSERT INTO henvalt.billing_measurements VALUES
 (fixture.id(701),fixture.id(1),fixture.id(601),10,10,'MEASURED','2026-12-01'),
 (fixture.id(702),fixture.id(1),fixture.id(602),10,2.5,'MEASURED','2026-12-01'),
 (fixture.id(703),fixture.id(2),fixture.id(601),10,999,'MEASURED','2026-12-01');
