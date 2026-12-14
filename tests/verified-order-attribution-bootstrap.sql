-- Targeted extension of existing ingest/billing fixture. No production restore.
-- Actual receipt, canonical and projection migrations run in the runner.
ALTER TABLE henvalt.canonical_events ADD COLUMN received_at timestamptz DEFAULT now();
ALTER TABLE henvalt.customers ADD COLUMN shopify_connection_id uuid;
ALTER TABLE henvalt.checkouts ADD COLUMN shopify_connection_id uuid;
ALTER TABLE henvalt.orders ADD COLUMN shopify_connection_id uuid;
ALTER TABLE henvalt.orders ALTER COLUMN id SET DEFAULT gen_random_uuid();
ALTER TABLE henvalt.opportunities ADD COLUMN shopify_connection_id uuid,ADD COLUMN expires_at timestamptz;
ALTER TABLE henvalt.recovery_sequences ADD COLUMN shopify_connection_id uuid;
ALTER TABLE henvalt.recovery_interventions ADD COLUMN shopify_connection_id uuid,ADD COLUMN step_number int DEFAULT 1;
ALTER TABLE henvalt.delivery_requests ADD COLUMN shopify_connection_id uuid,ADD COLUMN created_at timestamptz DEFAULT now();
ALTER TABLE henvalt.order_attributions ADD COLUMN shopify_connection_id uuid;
ALTER TABLE henvalt.order_attributions ADD CONSTRAINT fixture_unique_order_attribution UNIQUE(tenant_id,order_id);
CREATE TABLE henvalt.tracking_tokens(id uuid PRIMARY KEY,tenant_id uuid NOT NULL,intervention_id uuid NOT NULL,token text UNIQUE NOT NULL,created_at timestamptz NOT NULL,expires_at timestamptz NOT NULL);
-- Replace the existing test-only signature stub with real HMAC-SHA256 for this fixture.
-- The verifier and Vault data remain fixture adapters, never a production secret.
CREATE OR REPLACE FUNCTION henvalt.verify_shopify_webhook_hmac(p_hmac text,p_raw_body_base64 text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,henvalt,extensions,vault AS $fn$
 SELECT coalesce(p_hmac=encode(extensions.hmac(decode(p_raw_body_base64,'base64'),convert_to(decrypted_secret,'UTF8'),'sha256'),'base64'),false)
 FROM vault.decrypted_secrets WHERE name='henvalt_shopify_app_secret'
$fn$;
CREATE SCHEMA fixture;
CREATE FUNCTION fixture.id(n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid $$;
INSERT INTO vault.decrypted_secrets VALUES(fixture.id(900),'henvalt_shopify_app_secret','fixture-only-signing-secret');
INSERT INTO henvalt.tenants(id,status) VALUES(fixture.id(1),'ACTIVE'),(fixture.id(2),'ACTIVE');
INSERT INTO henvalt.shopify_connections(id,tenant_id,active,shop_domain) VALUES
 (fixture.id(11),fixture.id(1),true,'fixture-a.myshopify.com'),
 (fixture.id(12),fixture.id(2),true,'fixture-b.myshopify.com'),
 (fixture.id(13),fixture.id(1),false,'fixture-c.myshopify.com');
INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,shopify_customer_id,email,email_consent) VALUES
 (fixture.id(21),fixture.id(1),fixture.id(11),'a-customer','a@example.invalid',true),
 (fixture.id(22),fixture.id(2),fixture.id(12),'b-customer','b@example.invalid',true);
INSERT INTO henvalt.checkouts(id,tenant_id,shopify_connection_id,shopify_checkout_id,customer_id,created_at,updated_at) VALUES
 (fixture.id(31),fixture.id(1),fixture.id(11),'a-checkout',fixture.id(21),now()-interval '3 hours',now()-interval '3 hours'),
 (fixture.id(32),fixture.id(2),fixture.id(12),'b-checkout',fixture.id(22),now()-interval '3 hours',now()-interval '3 hours');
INSERT INTO henvalt.opportunities(id,tenant_id,shopify_connection_id,customer_id,checkout_id,opportunity_type,status,value_at_risk,currency,created_at,expires_at) VALUES
 (fixture.id(41),fixture.id(1),fixture.id(11),fixture.id(21),fixture.id(31),'ABANDONED_CHECKOUT','ELIGIBLE',100,'USD',now()-interval '3 hours',now()+interval '1 day'),
 (fixture.id(42),fixture.id(2),fixture.id(12),fixture.id(22),fixture.id(32),'ABANDONED_CHECKOUT','ELIGIBLE',200,'USD',now()-interval '3 hours',now()+interval '1 day');
-- Only delivery evidence is seeded; this is the attribution slice, not full E2E.
INSERT INTO henvalt.recovery_sequences(id,tenant_id,shopify_connection_id,opportunity_id,status) VALUES
 (fixture.id(51),fixture.id(1),fixture.id(11),fixture.id(41),'ACTIVE'),
 (fixture.id(52),fixture.id(2),fixture.id(12),fixture.id(42),'ACTIVE');
INSERT INTO henvalt.recovery_interventions(id,tenant_id,shopify_connection_id,opportunity_id,sequence_id,status,created_at,sent_at) VALUES
 (fixture.id(61),fixture.id(1),fixture.id(11),fixture.id(41),fixture.id(51),'SENT',now()-interval '2 hours',now()-interval '2 hours'),
 (fixture.id(62),fixture.id(2),fixture.id(12),fixture.id(42),fixture.id(52),'SENT',now()-interval '2 hours',now()-interval '2 hours');
INSERT INTO henvalt.delivery_requests(id,tenant_id,shopify_connection_id,intervention_id,opportunity_id,recovery_id,status,created_at) VALUES
 (fixture.id(71),fixture.id(1),fixture.id(11),fixture.id(61),fixture.id(41),fixture.id(51),'ACCEPTED',now()-interval '2 hours'),
 (fixture.id(72),fixture.id(2),fixture.id(12),fixture.id(62),fixture.id(42),fixture.id(52),'ACCEPTED',now()-interval '2 hours');
INSERT INTO henvalt.tracking_tokens VALUES
 (fixture.id(81),fixture.id(1),fixture.id(61),repeat('a',48),now()-interval '2 hours',now()+interval '1 day'),
 (fixture.id(82),fixture.id(2),fixture.id(62),repeat('b',48),now()-interval '2 hours',now()+interval '1 day');
INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,created_at) VALUES
 (fixture.id(1),'recovery_link_clicked','tracking_token',fixture.id(81),now()-interval '90 minutes'),
 (fixture.id(2),'recovery_link_clicked','tracking_token',fixture.id(82),now()-interval '90 minutes');
