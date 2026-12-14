-- Disposable source-shaped schema slice only; no Supabase credentials or live database.
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
CREATE SCHEMA henvalt;
GRANT USAGE ON SCHEMA henvalt TO service_role,anon,authenticated;
CREATE TYPE henvalt.event_class AS ENUM('RECOVERABLE','CONVERSION','ADJUSTMENT','OTHER');
CREATE TABLE henvalt.tenants(id uuid PRIMARY KEY,status text NOT NULL);
CREATE TABLE henvalt.shopify_connections(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 shop_domain text NOT NULL UNIQUE,active boolean NOT NULL);
CREATE TABLE henvalt.webhook_events(id uuid PRIMARY KEY,tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 source text NOT NULL,metadata jsonb NOT NULL DEFAULT '{}',received_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE henvalt.canonical_events(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
 webhook_event_id uuid REFERENCES henvalt.webhook_events(id),event_type text NOT NULL,event_class henvalt.event_class NOT NULL,
 source text NOT NULL,source_event_id text,customer_reference text,email text,anonymous_reference text,session_reference text,
 occurred_at timestamptz,received_at timestamptz NOT NULL DEFAULT now(),value_at_risk numeric,currency character(3),
 payload jsonb NOT NULL DEFAULT '{}',metadata jsonb NOT NULL DEFAULT '{}',idempotency_key text NOT NULL,
 correlation_id uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),UNIQUE(tenant_id,idempotency_key));
ALTER TABLE henvalt.canonical_events ENABLE ROW LEVEL SECURITY;
INSERT INTO henvalt.tenants VALUES ('00000000-0000-4000-8000-000000000001','ACTIVE'),('00000000-0000-4000-8000-000000000002','ACTIVE');
INSERT INTO henvalt.shopify_connections VALUES
 ('00000000-0000-4000-8000-000000000011','00000000-0000-4000-8000-000000000001','fixture-a.myshopify.com',true),
 ('00000000-0000-4000-8000-000000000012','00000000-0000-4000-8000-000000000001','fixture-b.myshopify.com',true),
 ('00000000-0000-4000-8000-000000000013','00000000-0000-4000-8000-000000000002','fixture-c.myshopify.com',true);
