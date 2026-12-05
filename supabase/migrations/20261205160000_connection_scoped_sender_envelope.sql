-- Exact per-connection MailerSend sender identity and immutable envelope snapshot.
-- Provider configuration remains tenant-scoped and may be shared by several
-- connection-specific identities. This migration is candidate-only.

BEGIN;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.shopify_connections'::regclass
       AND conname='shopify_connections_id_tenant_unique'
  ) THEN
    ALTER TABLE henvalt.shopify_connections
      ADD CONSTRAINT shopify_connections_id_tenant_unique UNIQUE (id, tenant_id);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.provider_configs'::regclass
       AND conname='provider_configs_id_tenant_unique'
  ) THEN
    ALTER TABLE henvalt.provider_configs
      ADD CONSTRAINT provider_configs_id_tenant_unique UNIQUE (id, tenant_id);
  END IF;
END
$$;

ALTER TABLE henvalt.sending_identities
  ADD COLUMN IF NOT EXISTS shopify_connection_id uuid;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.sending_identities'::regclass
       AND conname='sending_identities_id_tenant_connection_unique'
  ) THEN
    ALTER TABLE henvalt.sending_identities
      ADD CONSTRAINT sending_identities_id_tenant_connection_unique
      UNIQUE (id, tenant_id, shopify_connection_id);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.sending_identities'::regclass
       AND conname='sending_identities_shopify_connection_tenant_fkey'
  ) THEN
    ALTER TABLE henvalt.sending_identities
      ADD CONSTRAINT sending_identities_shopify_connection_tenant_fkey
      FOREIGN KEY (shopify_connection_id, tenant_id)
      REFERENCES henvalt.shopify_connections(id, tenant_id) NOT VALID;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.sending_identities'::regclass
       AND conname='sending_identities_provider_config_tenant_fkey'
  ) THEN
    ALTER TABLE henvalt.sending_identities
      ADD CONSTRAINT sending_identities_provider_config_tenant_fkey
      FOREIGN KEY (provider_config_id, tenant_id)
      REFERENCES henvalt.provider_configs(id, tenant_id) NOT VALID;
  END IF;
END
$$;

ALTER TABLE henvalt.shopify_sender_profiles
  ADD COLUMN IF NOT EXISTS profile_version bigint NOT NULL DEFAULT 1;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.shopify_sender_profiles'::regclass
       AND conname='shopify_sender_profiles_id_tenant_connection_unique'
  ) THEN
    ALTER TABLE henvalt.shopify_sender_profiles
      ADD CONSTRAINT shopify_sender_profiles_id_tenant_connection_unique
      UNIQUE (id, tenant_id, shopify_connection_id);
  END IF;
END
$$;

ALTER TABLE henvalt.delivery_requests
  ADD COLUMN IF NOT EXISTS sender_identity_id uuid,
  ADD COLUMN IF NOT EXISTS sender_profile_id uuid,
  ADD COLUMN IF NOT EXISTS sender_profile_version bigint,
  ADD COLUMN IF NOT EXISTS sender_envelope_sha256 text;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.delivery_requests'::regclass
       AND conname='delivery_requests_sender_identity_connection_fkey'
  ) THEN
    ALTER TABLE henvalt.delivery_requests
      ADD CONSTRAINT delivery_requests_sender_identity_connection_fkey
      FOREIGN KEY (sender_identity_id, tenant_id, shopify_connection_id)
      REFERENCES henvalt.sending_identities(id, tenant_id, shopify_connection_id)
      NOT VALID;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.delivery_requests'::regclass
       AND conname='delivery_requests_sender_profile_connection_fkey'
  ) THEN
    ALTER TABLE henvalt.delivery_requests
      ADD CONSTRAINT delivery_requests_sender_profile_connection_fkey
      FOREIGN KEY (sender_profile_id, tenant_id, shopify_connection_id)
      REFERENCES henvalt.shopify_sender_profiles(id, tenant_id, shopify_connection_id)
      NOT VALID;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid='henvalt.delivery_requests'::regclass
       AND conname='delivery_requests_sender_envelope_shape_check'
  ) THEN
    ALTER TABLE henvalt.delivery_requests
      ADD CONSTRAINT delivery_requests_sender_envelope_shape_check
      CHECK (
        (sender_identity_id IS NULL AND sender_profile_id IS NULL
         AND sender_profile_version IS NULL AND sender_envelope_sha256 IS NULL)
        OR
        (shopify_connection_id IS NOT NULL AND sender_identity_id IS NOT NULL
          AND sender_profile_id IS NOT NULL
          AND sender_profile_version IS NOT NULL AND sender_profile_version > 0
          AND sender_envelope_sha256 IS NOT NULL
          AND sender_envelope_sha256 ~ '^[0-9a-f]{64}$')
      ) NOT VALID;
  END IF;
END
$$;

ALTER TABLE henvalt.sending_identities
  VALIDATE CONSTRAINT sending_identities_shopify_connection_tenant_fkey;
ALTER TABLE henvalt.sending_identities
  VALIDATE CONSTRAINT sending_identities_provider_config_tenant_fkey;
ALTER TABLE henvalt.delivery_requests
  VALIDATE CONSTRAINT delivery_requests_sender_identity_connection_fkey;
ALTER TABLE henvalt.delivery_requests
  VALIDATE CONSTRAINT delivery_requests_sender_profile_connection_fkey;
ALTER TABLE henvalt.delivery_requests
  VALIDATE CONSTRAINT delivery_requests_sender_envelope_shape_check;

ALTER TABLE henvalt.delivery_requests
  ADD CONSTRAINT delivery_requests_provider_outcome_requires_egress
  CHECK (
    status NOT IN ('ACCEPTED','DELIVERED','UNKNOWN')
    OR provider_egress_started_at IS NOT NULL
  ) NOT VALID;

CREATE UNIQUE INDEX IF NOT EXISTS sending_identities_one_active_identity_per_connection_channel
  ON henvalt.sending_identities(tenant_id, shopify_connection_id, channel)
  WHERE active IS TRUE AND shopify_connection_id IS NOT NULL;

CREATE OR REPLACE FUNCTION henvalt.bump_shopify_sender_profile_version()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  IF NEW.profile IS DISTINCT FROM OLD.profile
     OR NEW.complete IS DISTINCT FROM OLD.complete
     OR NEW.postal_address_present IS DISTINCT FROM OLD.postal_address_present
     OR NEW.confirmed_at IS DISTINCT FROM OLD.confirmed_at THEN
    NEW.profile_version := OLD.profile_version + 1;
  ELSE
    NEW.profile_version := OLD.profile_version;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.bump_shopify_sender_profile_version()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS shopify_sender_profile_version_bump
  ON henvalt.shopify_sender_profiles;
CREATE TRIGGER shopify_sender_profile_version_bump
BEFORE UPDATE ON henvalt.shopify_sender_profiles
FOR EACH ROW EXECUTE FUNCTION henvalt.bump_shopify_sender_profile_version();

CREATE OR REPLACE FUNCTION henvalt.guard_delivery_sender_envelope_snapshot()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  IF OLD.sender_envelope_sha256 IS NOT NULL AND (
       NEW.sender_identity_id IS DISTINCT FROM OLD.sender_identity_id
    OR NEW.sender_profile_id IS DISTINCT FROM OLD.sender_profile_id
    OR NEW.sender_profile_version IS DISTINCT FROM OLD.sender_profile_version
    OR NEW.sender_envelope_sha256 IS DISTINCT FROM OLD.sender_envelope_sha256
  ) THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_ENVELOPE_IMMUTABLE'
      USING ERRCODE = '55000';
  END IF;

  IF OLD.sender_envelope_sha256 IS NULL
     AND NEW.sender_envelope_sha256 IS NOT NULL
     AND (OLD.status <> 'PENDING' OR NEW.status <> 'PENDING') THEN
    RAISE EXCEPTION 'DELIVERY_SENDER_ENVELOPE_CLAIM_TRANSITION_REQUIRED'
      USING ERRCODE = '55000';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_delivery_sender_envelope_snapshot()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS delivery_requests_sender_envelope_immutable
  ON henvalt.delivery_requests;
CREATE TRIGGER delivery_requests_sender_envelope_immutable
BEFORE UPDATE ON henvalt.delivery_requests
FOR EACH ROW EXECUTE FUNCTION henvalt.guard_delivery_sender_envelope_snapshot();

CREATE OR REPLACE FUNCTION henvalt.build_mailersend_delivery_envelope(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_envelope jsonb;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_ENVELOPE_IDENTITY_REQUIRED'
      USING ERRCODE = '22023';
  END IF;

  SELECT jsonb_build_object(
    'shopify_connection_id', sc.id,
    'sending_identity_id', si.id,
    'sender_profile_id', sp.id,
    'sender_profile_version', sp.profile_version,
    'provider_config_id', pc.id,
    'sender_identity_updated_at', si.updated_at,
    'provider_config_updated_at', pc.updated_at,
    'to', m.recipient,
    'from_email', si.sender_reference,
    'from_name', NULLIF(btrim(sp.profile->>'legal_business_name'), ''),
    'reply_to', COALESCE(
      NULLIF(btrim(si.metadata->>'reply_to'), ''),
      NULLIF(btrim(sp.profile->>'contact_email'), ''),
      si.sender_reference
    ),
    'subject', m.subject,
    'html_body', henvalt.render_shopify_sender_identity_footer(sc.id, m.body),
    'text_body', henvalt.render_email_plain_text(
      henvalt.render_shopify_sender_identity_footer(sc.id, m.body)
    ),
    'provider', si.provider,
    'delivery_mode', si.delivery_mode::text,
    'verified_domain', lower(NULLIF(btrim(pc.configuration->>'verified_domain'), ''))
  )
    INTO v_envelope
    FROM henvalt.delivery_requests dr
    JOIN henvalt.shopify_connections sc
      ON sc.id = dr.shopify_connection_id
     AND sc.tenant_id = dr.tenant_id
     AND sc.active IS TRUE
    JOIN henvalt.tenants t
      ON t.id = dr.tenant_id
     AND t.status = 'ACTIVE'
    JOIN henvalt.recovery_interventions ri
      ON ri.id = dr.intervention_id
     AND ri.tenant_id = dr.tenant_id
     AND ri.shopify_connection_id = sc.id
     AND ri.opportunity_id = dr.opportunity_id
     AND ri.sequence_id = dr.recovery_id
    JOIN henvalt.recovery_sequences rs
      ON rs.id = dr.recovery_id
     AND rs.tenant_id = dr.tenant_id
     AND rs.shopify_connection_id = sc.id
     AND rs.opportunity_id = dr.opportunity_id
    JOIN henvalt.opportunities o
      ON o.id = dr.opportunity_id
     AND o.tenant_id = dr.tenant_id
     AND o.shopify_connection_id = sc.id
    JOIN henvalt.messages m
      ON m.id = dr.message_reference
     AND m.tenant_id = dr.tenant_id
     AND m.intervention_id = dr.intervention_id
    JOIN henvalt.sending_identities si
      ON si.tenant_id = dr.tenant_id
     AND si.shopify_connection_id = sc.id
     AND si.channel = dr.channel
     AND si.delivery_mode = dr.delivery_mode
     AND si.active IS TRUE
    JOIN henvalt.provider_configs pc
      ON pc.id = si.provider_config_id
     AND pc.tenant_id = dr.tenant_id
     AND pc.channel = dr.channel
     AND pc.active IS TRUE
     AND lower(pc.provider) = lower(si.provider)
    JOIN henvalt.shopify_sender_profiles sp
      ON sp.tenant_id = dr.tenant_id
     AND sp.shopify_connection_id = sc.id
     AND sp.complete IS TRUE
     AND sp.postal_address_present IS TRUE
     AND sp.confirmed_at IS NOT NULL
   WHERE dr.id = p_delivery_request_id
     AND dr.tenant_id = p_tenant_id
     AND dr.shopify_connection_id IS NOT NULL
     AND dr.channel = 'EMAIL'
     AND lower(COALESCE(dr.provider, '')) = 'mailersend'
     AND lower(si.provider) = 'mailersend'
     AND dr.delivery_mode = 'HENVALT_MANAGED'
     AND si.delivery_mode = 'HENVALT_MANAGED'
     AND pc.configuration->>'credential_validated' = 'true'
     AND NULLIF(btrim(pc.configuration->>'verified_domain'), '') IS NOT NULL
     AND pc.credentials_secret_ref IS NOT NULL
     AND pc.credentials_secret_ref::text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     AND si.sender_reference ~* '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
     AND (
       lower(split_part(si.sender_reference, '@', 2)) =
         lower(pc.configuration->>'verified_domain')
       OR lower(split_part(si.sender_reference, '@', 2)) LIKE
         '%.' || lower(pc.configuration->>'verified_domain')
     )
     AND NULLIF(btrim(sp.profile->>'legal_business_name'), '') IS NOT NULL
     AND NULLIF(btrim(sp.profile->>'address_line_1'), '') IS NOT NULL
     AND NULLIF(btrim(sp.profile->>'city'), '') IS NOT NULL
     AND COALESCE(
       NULLIF(btrim(sp.profile->>'country_name'), ''),
       NULLIF(btrim(sp.profile->>'country_code'), '')
     ) IS NOT NULL
     AND NULLIF(btrim(m.recipient), '') IS NOT NULL
     AND lower(m.recipient) = lower(dr.recipient_reference)
     AND NULLIF(btrim(m.subject), '') IS NOT NULL
     AND NULLIF(btrim(m.body), '') IS NOT NULL
   LIMIT 1;

  RETURN v_envelope;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.build_mailersend_delivery_envelope(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON COLUMN henvalt.sending_identities.shopify_connection_id IS
  'Exact Shopify connection this sender identity serves. Provider configuration may remain tenant-scoped and shared; delivery resolution never falls back to an unscoped identity.';
COMMENT ON COLUMN henvalt.delivery_requests.sender_envelope_sha256 IS
  'Immutable database-computed fingerprint of the exact connection-scoped sender, profile version, provider configuration version, recipient and rendered message envelope.';
COMMENT ON FUNCTION henvalt.build_mailersend_delivery_envelope(uuid, uuid) IS
  'Internal read-only resolver. Derives connection from the locked delivery request and exact recovery lineage; returns one connection-scoped identity, shared tenant provider config, confirmed sender profile and rendered message envelope, or NULL.';

COMMIT;
