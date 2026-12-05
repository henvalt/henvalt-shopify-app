\set ON_ERROR_STOP on
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;

CREATE SCHEMA henvalt;
CREATE TABLE henvalt.tenants(id uuid PRIMARY KEY, status text NOT NULL);
CREATE TABLE henvalt.shopify_connections(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
  shop_domain text NOT NULL, active boolean NOT NULL DEFAULT true
);
CREATE TABLE henvalt.provider_configs(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
  channel text NOT NULL, provider text NOT NULL, active boolean NOT NULL,
  credentials_secret_ref text NOT NULL, configuration jsonb NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE henvalt.sending_identities(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
  channel text NOT NULL, delivery_mode text NOT NULL, provider text NOT NULL,
  sender_reference text NOT NULL, provider_config_id uuid NOT NULL REFERENCES henvalt.provider_configs(id),
  active boolean NOT NULL, metadata jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE henvalt.shopify_sender_profiles(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id),
  shopify_connection_id uuid NOT NULL REFERENCES henvalt.shopify_connections(id),
  profile jsonb NOT NULL, complete boolean NOT NULL, postal_address_present boolean NOT NULL,
  confirmed_at timestamptz, updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(shopify_connection_id), UNIQUE(tenant_id,shopify_connection_id)
);
CREATE TABLE henvalt.opportunities(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL, shopify_connection_id uuid NOT NULL,
  status text NOT NULL, metadata jsonb NOT NULL DEFAULT '{}'
);
CREATE TABLE henvalt.recovery_sequences(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL, shopify_connection_id uuid NOT NULL,
  opportunity_id uuid NOT NULL, status text NOT NULL
);
CREATE TABLE henvalt.recovery_interventions(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL, shopify_connection_id uuid NOT NULL,
  opportunity_id uuid NOT NULL, sequence_id uuid NOT NULL, status text NOT NULL
);
CREATE TABLE henvalt.messages(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL, intervention_id uuid NOT NULL,
  recipient text NOT NULL, subject text NOT NULL, body text NOT NULL
);
CREATE TABLE henvalt.delivery_requests(
  id uuid PRIMARY KEY, tenant_id uuid NOT NULL, shopify_connection_id uuid,
  intervention_id uuid NOT NULL, opportunity_id uuid NOT NULL, recovery_id uuid NOT NULL,
  message_reference uuid NOT NULL, recipient_reference text NOT NULL,
  channel text NOT NULL, delivery_mode text NOT NULL, provider text NOT NULL,
  status text NOT NULL, provider_claimed_at timestamptz,
  generation_number integer NOT NULL DEFAULT 1, provider_egress_started_at timestamptz
);

CREATE OR REPLACE FUNCTION henvalt.render_shopify_sender_identity_footer(uuid,text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path=henvalt,pg_temp
AS $$
  SELECT $2 || '<footer>' || (SELECT profile->>'legal_business_name'
    FROM henvalt.shopify_sender_profiles WHERE shopify_connection_id=$1) || '</footer>'
$$;
CREATE OR REPLACE FUNCTION henvalt.render_email_plain_text(text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
