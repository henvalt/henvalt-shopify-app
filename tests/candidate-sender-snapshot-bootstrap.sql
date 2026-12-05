-- Isolated PostgreSQL 17 behavioral fixture for the integrated sender snapshot.
-- This is a focused synthetic fixture, NOT a production schema clone.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
CREATE SCHEMA henvalt;
CREATE SCHEMA auth;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'service_role'::text $$;
CREATE SCHEMA vault;
CREATE TABLE vault.decrypted_secrets(id uuid PRIMARY KEY, name text UNIQUE, decrypted_secret text NOT NULL);
CREATE SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE TYPE henvalt.tenant_status AS ENUM ('ACTIVE','INACTIVE');
CREATE TYPE henvalt.delivery_state AS ENUM ('PENDING','ACCEPTED','DELIVERED','FAILED','REJECTED','UNKNOWN');
CREATE TYPE henvalt.intervention_status AS ENUM ('PENDING','SENDING','SENT','DELIVERED','FAILED','CANCELLED');
CREATE TYPE henvalt.opportunity_type AS ENUM ('ABANDONED_CHECKOUT','ABANDONED_CART','BROWSE_ABANDONMENT','PAYMENT_FAILURE','PAYMENT_DECLINED');
CREATE TABLE henvalt.tenants(id uuid primary key, status henvalt.tenant_status not null, settings jsonb not null default '{}');
CREATE TABLE henvalt.shopify_connections(id uuid primary key, tenant_id uuid not null, active boolean not null, shop_domain text not null);
CREATE TABLE henvalt.delivery_requests(
 id uuid primary key, tenant_id uuid not null, intervention_id uuid, recovery_id uuid, opportunity_id uuid,
 channel text, recipient_reference text, idempotency_key text,
 status henvalt.delivery_state NOT NULL DEFAULT 'PENDING', scheduled_at timestamptz,
 provider text, delivery_mode text, message_reference uuid, tracking_token text,
 shopify_connection_id uuid, updated_at timestamptz default now(),
 provider_claimed_at timestamptz, generation_number integer NOT NULL DEFAULT 1,
 provider_egress_started_at timestamptz, provider_message_id text
);
CREATE TABLE henvalt.recovery_interventions(
 id uuid primary key, tenant_id uuid not null, status henvalt.intervention_status, channel text, scheduled_at timestamptz,
 shopify_connection_id uuid, opportunity_id uuid, sequence_id uuid, correlation_id uuid,
 sent_at timestamptz, delivered_at timestamptz, step_number integer, delivery_frozen_at timestamptz, updated_at timestamptz default now()
);
CREATE TABLE henvalt.recovery_sequences(
 id uuid primary key, tenant_id uuid not null, status text, shopify_connection_id uuid, opportunity_id uuid
);
CREATE TABLE henvalt.opportunities(
 id uuid primary key, tenant_id uuid not null, status text, shopify_connection_id uuid,
 metadata jsonb not null default '{}', opportunity_type henvalt.opportunity_type,
 customer_id uuid, created_at timestamptz default now(), source_event_id uuid,
 checkout_id uuid, expires_at timestamptz
);
CREATE TABLE henvalt.customers(id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid, email text, email_consent boolean NOT NULL DEFAULT true);
CREATE TABLE henvalt.checkouts(
 id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
 customer_id uuid, session_reference text, created_at timestamptz default now(), updated_at timestamptz default now(), metadata jsonb not null default '{}'
);
CREATE TABLE henvalt.canonical_events (
 id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
 source text not null, event_type text not null, session_reference text, occurred_at timestamptz
);
CREATE TABLE henvalt.sessions (
 id uuid primary key, tenant_id uuid not null, session_reference text not null,
 shopify_connection_id uuid, UNIQUE (tenant_id, session_reference)
);
CREATE TABLE henvalt.session_aliases (
 tenant_id uuid not null, alias_reference text not null, session_reference text not null,
 PRIMARY KEY (tenant_id, alias_reference)
);
CREATE TABLE henvalt.orders(
 id uuid primary key, tenant_id uuid not null, customer_id uuid, checkout_id uuid,
 shopify_connection_id uuid, ordered_at timestamptz, financial_status text, cancelled_at timestamptz
);
CREATE TABLE henvalt.messages(
 id uuid primary key, tenant_id uuid not null, intervention_id uuid, recipient text,
 subject text, body text, metadata jsonb not null default '{}'
);
CREATE TABLE henvalt.sending_identities(
 id uuid primary key, tenant_id uuid not null, channel text, active boolean,
 sender_reference text, created_at timestamptz default now(), updated_at timestamptz default now(),
 provider_config_id uuid, provider text, delivery_mode text, metadata jsonb not null default '{}'
);
CREATE TABLE henvalt.provider_configs(
 id uuid primary key, tenant_id uuid not null, channel text, active boolean,
 provider text, credentials_secret_ref text, configuration jsonb not null default '{}',
 created_at timestamptz default now(), updated_at timestamptz default now()
);
CREATE TABLE henvalt.email_suppressions(
 tenant_id uuid not null, active boolean, customer_id uuid, email_normalized text
);
CREATE TABLE henvalt.shopify_sender_profiles(
 id uuid primary key default gen_random_uuid(), tenant_id uuid not null,
 shopify_connection_id uuid not null, profile jsonb not null,
 complete boolean not null, postal_address_present boolean not null,
 confirmed_at timestamptz, updated_at timestamptz default now(),
 UNIQUE(shopify_connection_id), UNIQUE(tenant_id,shopify_connection_id)
);
CREATE TABLE henvalt.customer_conversations(
 id uuid primary key default gen_random_uuid(), tenant_id uuid not null,
 delivery_request_id uuid, customer_id uuid, opportunity_id uuid, recovery_id uuid,
 intervention_id uuid, reply_token_hash text, status text NOT NULL DEFAULT 'ACTIVE',
 updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(tenant_id,delivery_request_id)
);
CREATE TABLE henvalt.delivery_attempts(
 id uuid primary key, tenant_id uuid not null, delivery_request_id uuid not null,
 attempt_number integer not null, provider text, provider_message_id text,
 provider_status_code integer, state henvalt.delivery_state NOT NULL,
 error_class text, retryable boolean not null default false,
 provider_response jsonb not null default '{}', attempted_at timestamptz not null default now(),
 shopify_connection_id uuid
);
CREATE TABLE henvalt.audit_log(
 tenant_id uuid, event_name text, entity_type text, entity_id uuid, correlation_id uuid,
 actor_type text, actor_reference text, payload jsonb
);
CREATE OR REPLACE FUNCTION henvalt.browse_opportunity_advanced(uuid,text,uuid,timestamptz)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT false $$;
CREATE OR REPLACE FUNCTION henvalt.evaluate_opportunity_communication_eligibility(uuid,uuid)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$ SELECT '{"allowed":true}'::jsonb $$;
CREATE OR REPLACE FUNCTION henvalt.render_sender_identity_footer(uuid,text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $2 $$;
CREATE OR REPLACE FUNCTION henvalt.render_email_plain_text(text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
CREATE OR REPLACE FUNCTION henvalt.render_shopify_sender_identity_footer(uuid,text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path=henvalt,pg_temp
AS $$
 SELECT $2 || '<footer>' || (SELECT profile->>'legal_business_name'
   FROM henvalt.shopify_sender_profiles WHERE shopify_connection_id=$1) || '</footer>'
$$;
CREATE OR REPLACE FUNCTION henvalt.assert_provider_sending_enabled()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN RETURN; END $$;

INSERT INTO henvalt.tenants(id,status,settings) VALUES
 ('11111111-1111-4111-8111-111111111111','ACTIVE',
  '{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"eventType":"abandoned_checkout","enabled":true}]}}}');
INSERT INTO henvalt.shopify_connections(id,tenant_id,active,shop_domain) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','11111111-1111-4111-8111-111111111111',true,'shop-a.myshopify.com'),
 ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','11111111-1111-4111-8111-111111111111',true,'shop-b.myshopify.com');

INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,email) VALUES
 ('cccccccc-cccc-4ccc-8ccc-cccccccccccc','11111111-1111-4111-8111-111111111111','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','buyer@example.test');
INSERT INTO henvalt.customers(id,tenant_id,shopify_connection_id,email) VALUES
 ('22222222-2222-4222-8222-222222222222','11111111-1111-4111-8111-111111111111','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','different-buyer@example.test');
INSERT INTO henvalt.checkouts(id,tenant_id,shopify_connection_id,customer_id,metadata) VALUES
 ('dddddddd-dddd-4ddd-8ddd-dddddddddddd','11111111-1111-4111-8111-111111111111','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc','{"shop_domain":"shop-a.myshopify.com"}');
INSERT INTO henvalt.opportunities(id,tenant_id,status,shopify_connection_id,metadata,opportunity_type,customer_id,checkout_id,created_at) VALUES
 ('eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','11111111-1111-4111-8111-111111111111','ELIGIBLE','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','{"shop_domain":"shop-a.myshopify.com"}','ABANDONED_CHECKOUT','cccccccc-cccc-4ccc-8ccc-cccccccccccc','dddddddd-dddd-4ddd-8ddd-dddddddddddd',now()-interval '10 minutes');
INSERT INTO henvalt.recovery_sequences(id,tenant_id,status,shopify_connection_id,opportunity_id) VALUES
 ('ffffffff-ffff-4fff-8fff-ffffffffffff','11111111-1111-4111-8111-111111111111','ACTIVE','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee');
INSERT INTO henvalt.recovery_interventions(id,tenant_id,status,channel,shopify_connection_id,opportunity_id,sequence_id,correlation_id,step_number) VALUES
 ('99999999-9999-4999-8999-999999999999','11111111-1111-4111-8111-111111111111','SENDING','EMAIL','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','ffffffff-ffff-4fff-8fff-ffffffffffff','12121212-1212-4212-8212-121212121212',1);
INSERT INTO henvalt.messages(id,tenant_id,intervention_id,recipient,subject,body,metadata) VALUES
 ('13131313-1313-4313-8313-131313131313','11111111-1111-4111-8111-111111111111','99999999-9999-4999-8999-999999999999','buyer@example.test','Your checkout','Please finish checkout. https://example.test/unsub','{"unsubscribe_url":"https://example.test/unsub"}');
INSERT INTO henvalt.provider_configs(id,tenant_id,channel,active,provider,credentials_secret_ref) VALUES
 ('14141414-1414-4414-8414-141414141414','11111111-1111-4111-8111-111111111111','EMAIL',true,'mailersend','vault://synthetic');
INSERT INTO henvalt.sending_identities(id,tenant_id,channel,active,sender_reference,provider_config_id,provider,delivery_mode,metadata) VALUES
 ('15151515-1515-4515-8515-151515151515','11111111-1111-4111-8111-111111111111','EMAIL',true,'sender@example.test','14141414-1414-4414-8414-141414141414','mailersend','HENVALT_MANAGED','{}');
INSERT INTO henvalt.delivery_requests(id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,recipient_reference,idempotency_key,status,provider,delivery_mode,message_reference,shopify_connection_id) VALUES
 ('16161616-1616-4616-8616-161616161616','11111111-1111-4111-8111-111111111111','99999999-9999-4999-8999-999999999999','ffffffff-ffff-4fff-8fff-ffffffffffff','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','EMAIL','buyer@example.test','idempotency-a','PENDING','mailersend','HENVALT_MANAGED','13131313-1313-4313-8313-131313131313','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');

-- Synthetic retry-job lease stub for the isolated PG17 claim/egress fixture.
-- Production-shaped retry-job lease behavior is covered by the separate
-- delivery-generation acceptance suite.
CREATE OR REPLACE FUNCTION henvalt.renew_delivery_retry_job_lease(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_retry_job_id uuid,
  p_retry_worker_id text,
  p_generation_number integer
)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt
AS $$
  SELECT p_tenant_id IS NOT NULL
     AND p_delivery_request_id IS NOT NULL
     AND p_retry_job_id IS NOT NULL
     AND NULLIF(btrim(p_retry_worker_id),'') IS NOT NULL
     AND p_generation_number BETWEEN 2 AND 3;
$$;
