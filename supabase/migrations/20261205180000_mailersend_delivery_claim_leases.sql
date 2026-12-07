-- HENVALT MailerSend delivery claim leases and attempt fencing.
-- Candidate migration only. No production deployment is performed by this file.
-- SQL delimiter correction reviewed 2026-12-06.

ALTER TABLE henvalt.delivery_requests
  ADD COLUMN IF NOT EXISTS provider_claim_token_hash text,
  ADD COLUMN IF NOT EXISTS provider_claim_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS provider_claim_epoch bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS current_attempt_id uuid;

ALTER TABLE henvalt.delivery_attempts
  ADD COLUMN IF NOT EXISTS claim_token_hash text,
  ADD COLUMN IF NOT EXISTS fence_epoch bigint,
  ADD COLUMN IF NOT EXISTS worker_id text,
  ADD COLUMN IF NOT EXISTS lease_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS egress_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS finalized_at timestamptz;

CREATE INDEX IF NOT EXISTS delivery_requests_provider_claim_expiry_idx
  ON henvalt.delivery_requests(provider_claim_expires_at, id)
  WHERE status = 'PENDING'
    AND provider_claim_expires_at IS NOT NULL
    AND provider_egress_started_at IS NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'henvalt.delivery_requests'::regclass
       AND conname = 'delivery_requests_current_attempt_fk'
  ) THEN
    ALTER TABLE henvalt.delivery_requests
      ADD CONSTRAINT delivery_requests_current_attempt_fk
      FOREIGN KEY (current_attempt_id)
      REFERENCES henvalt.delivery_attempts(id)
      ON DELETE RESTRICT
      NOT VALID;
  END IF;
END;
$$;

ALTER TABLE henvalt.delivery_requests
  VALIDATE CONSTRAINT delivery_requests_current_attempt_fk;

CREATE TABLE IF NOT EXISTS henvalt.delivery_attempt_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  delivery_request_id uuid NOT NULL REFERENCES henvalt.delivery_requests(id) ON DELETE RESTRICT,
  attempt_id uuid NOT NULL REFERENCES henvalt.delivery_attempts(id) ON DELETE RESTRICT,
  event_key text NOT NULL,
  event_type text NOT NULL CHECK (event_type IN (
    'CLAIMED',
    'EGRESS_BEGUN',
    'CREDENTIAL_FAILED',
    'PRE_EGRESS_FAILED',
    'PROVIDER_ACCEPTED',
    'PROVIDER_DELIVERED',
    'REJECTED_PERMANENT',
    'REJECTED_RETRYABLE',
    'OUTCOME_AMBIGUOUS',
    'LEASE_EXPIRED_PRE',
    'LEASE_EXPIRED_POST',
    'LATE_RESPONSE',
    'OUTCOME_CONFLICT',
    'ENVELOPE_STALE'
  )),
  occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  http_status integer,
  provider_message_id text,
  detail jsonb NOT NULL DEFAULT '{}'::jsonb,
  CONSTRAINT delivery_attempt_events_attempt_event_key UNIQUE (attempt_id, event_key),
  CONSTRAINT delivery_attempt_events_request_event_key UNIQUE (delivery_request_id, event_key)
);

CREATE INDEX IF NOT EXISTS delivery_attempt_events_request_time_idx
  ON henvalt.delivery_attempt_events(tenant_id, delivery_request_id, occurred_at DESC);

CREATE OR REPLACE FUNCTION henvalt.reject_delivery_attempt_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'DELIVERY_ATTEMPT_EVENTS_APPEND_ONLY';
END;
$$;

DROP TRIGGER IF EXISTS delivery_attempt_events_append_only ON henvalt.delivery_attempt_events;
CREATE TRIGGER delivery_attempt_events_append_only
BEFORE UPDATE OR DELETE ON henvalt.delivery_attempt_events
FOR EACH ROW EXECUTE FUNCTION henvalt.reject_delivery_attempt_event_mutation();

CREATE OR REPLACE FUNCTION henvalt.guard_delivery_attempt_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
     OR NEW.delivery_request_id IS DISTINCT FROM OLD.delivery_request_id
     OR NEW.attempt_number IS DISTINCT FROM OLD.attempt_number
     OR NEW.provider IS DISTINCT FROM OLD.provider
     OR NEW.shopify_connection_id IS DISTINCT FROM OLD.shopify_connection_id
     OR NEW.claim_token_hash IS DISTINCT FROM OLD.claim_token_hash
     OR NEW.fence_epoch IS DISTINCT FROM OLD.fence_epoch
     OR NEW.worker_id IS DISTINCT FROM OLD.worker_id
     OR NEW.lease_expires_at IS DISTINCT FROM OLD.lease_expires_at
     OR NEW.attempted_at IS DISTINCT FROM OLD.attempted_at THEN
    RAISE EXCEPTION 'DELIVERY_ATTEMPT_IDENTITY_IMMUTABLE';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS delivery_attempt_identity_immutable ON henvalt.delivery_attempts;
CREATE TRIGGER delivery_attempt_identity_immutable
BEFORE UPDATE ON henvalt.delivery_attempts
FOR EACH ROW EXECUTE FUNCTION henvalt.guard_delivery_attempt_identity();

CREATE OR REPLACE FUNCTION henvalt.reject_delivery_attempt_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'DELIVERY_ATTEMPTS_APPEND_ONLY';
END;
$$;

DROP TRIGGER IF EXISTS delivery_attempts_no_delete ON henvalt.delivery_attempts;
CREATE TRIGGER delivery_attempts_no_delete
BEFORE DELETE ON henvalt.delivery_attempts
FOR EACH ROW EXECUTE FUNCTION henvalt.reject_delivery_attempt_delete();

-- The existing billing/reservation triggers are INSERT-only. A claimed attempt is
-- inserted as PENDING (not billable); these UPDATE triggers apply the existing
-- measurement/reservation policy when a result is recorded or a lease is reaped.
DO $$
BEGIN
  IF to_regprocedure('henvalt.measure_email_usage_after_attempt()') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS measure_email_usage_after_attempt_update ON henvalt.delivery_attempts;
    CREATE TRIGGER measure_email_usage_after_attempt_update
    AFTER UPDATE OF state, provider_status_code, provider_response ON henvalt.delivery_attempts
    FOR EACH ROW EXECUTE FUNCTION henvalt.measure_email_usage_after_attempt();
  END IF;
  IF to_regprocedure('henvalt.sync_email_usage_reservation_after_attempt()') IS NOT NULL THEN
    DROP TRIGGER IF EXISTS sync_email_usage_reservation_after_attempt_update ON henvalt.delivery_attempts;
    CREATE TRIGGER sync_email_usage_reservation_after_attempt_update
    AFTER UPDATE OF state, provider_status_code, provider_response ON henvalt.delivery_attempts
    FOR EACH ROW EXECUTE FUNCTION henvalt.sync_email_usage_reservation_after_attempt();
  END IF;
END;
$$;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON henvalt.delivery_attempt_events FROM PUBLIC, anon, authenticated, service_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON henvalt.delivery_attempts FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION henvalt.claim_mailersend_delivery_v2(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_worker_id text,
  p_lease_seconds integer DEFAULT 120
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, extensions, vault, pg_temp
AS $$
DECLARE
  v_provider_token text;
  v_claim_token text;
  v_claim_hash text;
  v_attempt_id uuid;
  v_attempt_number integer;
  v_epoch bigint;
  v_expires_at timestamptz;
  v_connection_id uuid;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL
     OR NULLIF(btrim(p_worker_id), '') IS NULL
     OR length(p_worker_id) > 128
     OR p_lease_seconds IS NULL
     OR p_lease_seconds NOT BETWEEN 30 AND 300 THEN
    RAISE EXCEPTION 'INVALID_DELIVERY_CLAIM_ARGUMENTS';
  END IF;

  v_claim_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_claim_hash := encode(extensions.digest(v_claim_token, 'sha256'), 'hex');

  -- This existing SECURITY DEFINER routine locks the intervention/request,
  -- verifies exact sender eligibility and releases the provider credential.
  -- Its write and the lease/attempt writes below share this transaction.
  v_provider_token := henvalt.get_mailersend_token_for_delivery_legacy_v1(
    p_tenant_id, p_delivery_request_id
  );
  IF NULLIF(btrim(v_provider_token), '') IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_PROVIDER_CREDENTIAL_UNAVAILABLE';
  END IF;

  SELECT dr.shopify_connection_id,
         COALESCE(dr.provider_claim_epoch, 0) + 1
    INTO v_connection_id, v_epoch
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id
     AND dr.tenant_id = p_tenant_id
     AND dr.status = 'PENDING'
     AND dr.provider_claimed_at IS NOT NULL
     AND dr.provider_egress_started_at IS NULL
     AND dr.provider_claim_token_hash IS NULL
     AND dr.provider_claim_expires_at IS NULL
     AND dr.current_attempt_id IS NULL
   FOR UPDATE;

  IF NOT FOUND OR v_connection_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_CLAIM_NOT_AVAILABLE';
  END IF;

  SELECT COALESCE(MAX(a.attempt_number), 0) + 1
    INTO v_attempt_number
    FROM henvalt.delivery_attempts a
   WHERE a.tenant_id = p_tenant_id
     AND a.delivery_request_id = p_delivery_request_id;

  v_attempt_id := gen_random_uuid();
  v_expires_at := clock_timestamp() + make_interval(secs => p_lease_seconds);

  INSERT INTO henvalt.delivery_attempts (
    id, tenant_id, delivery_request_id, attempt_number, provider,
    state, shopify_connection_id, claim_token_hash, fence_epoch,
    worker_id, lease_expires_at, egress_started_at, finalized_at
  ) VALUES (
    v_attempt_id, p_tenant_id, p_delivery_request_id, v_attempt_number,
    'mailersend', 'PENDING', v_connection_id, v_claim_hash, v_epoch,
    p_worker_id, v_expires_at, NULL, NULL
  );

  UPDATE henvalt.delivery_requests
     SET provider_claim_token_hash = v_claim_hash,
         provider_claim_expires_at = v_expires_at,
         provider_claim_epoch = v_epoch,
         current_attempt_id = v_attempt_id,
         updated_at = clock_timestamp()
   WHERE id = p_delivery_request_id
     AND tenant_id = p_tenant_id
     AND status = 'PENDING'
     AND provider_claimed_at IS NOT NULL
     AND provider_egress_started_at IS NULL
     AND provider_claim_token_hash IS NULL
     AND provider_claim_expires_at IS NULL
     AND current_attempt_id IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_CLAIM_RACE_LOST';
  END IF;

  INSERT INTO henvalt.delivery_attempt_events (
    tenant_id, delivery_request_id, attempt_id, event_key, event_type, detail
  ) VALUES (
    p_tenant_id, p_delivery_request_id, v_attempt_id,
    'claim:' || v_epoch::text, 'CLAIMED',
    jsonb_build_object('worker_id', p_worker_id, 'fence_epoch', v_epoch, 'lease_expires_at', v_expires_at)
  );

  RETURN jsonb_build_object(
    'provider_token', v_provider_token,
    'claim_token', v_claim_token,
    'attempt_id', v_attempt_id,
    'fence_epoch', v_epoch,
    'lease_expires_at', v_expires_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION henvalt.begin_mailersend_delivery_egress_v2(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_attempt_id uuid,
  p_claim_token text,
  p_fence_epoch bigint,
  p_retry_job_id uuid DEFAULT NULL,
  p_retry_worker_id text DEFAULT NULL,
  p_generation_number integer DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, extensions, pg_temp
AS $$
DECLARE
  v_intervention_id uuid;
  v_request henvalt.delivery_requests%ROWTYPE;
  v_attempt henvalt.delivery_attempts%ROWTYPE;
  v_retry_lease_ok boolean;
  v_marked boolean;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL OR p_attempt_id IS NULL
     OR NULLIF(p_claim_token, '') IS NULL OR p_fence_epoch IS NULL THEN
    RETURN false;
  END IF;

  IF p_retry_job_id IS NOT NULL OR p_retry_worker_id IS NOT NULL OR p_generation_number IS NOT NULL THEN
    IF p_retry_job_id IS NULL OR NULLIF(btrim(p_retry_worker_id), '') IS NULL
       OR p_generation_number NOT BETWEEN 2 AND 3 THEN
      RETURN false;
    END IF;
    v_retry_lease_ok := henvalt.renew_delivery_retry_job_lease(
      p_tenant_id, p_delivery_request_id, p_retry_job_id, p_retry_worker_id, p_generation_number
    );
    IF v_retry_lease_ok IS DISTINCT FROM true THEN
      RETURN false;
    END IF;
  END IF;

  SELECT dr.intervention_id
    INTO v_intervention_id
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id AND dr.tenant_id = p_tenant_id;
  IF NOT FOUND OR v_intervention_id IS NULL THEN
    RETURN false;
  END IF;

  PERFORM 1
    FROM henvalt.recovery_interventions ri
   WHERE ri.id = v_intervention_id AND ri.tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  SELECT *
    INTO v_request
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id AND dr.tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  SELECT *
    INTO v_attempt
    FROM henvalt.delivery_attempts a
   WHERE a.id = p_attempt_id
     AND a.tenant_id = p_tenant_id
     AND a.delivery_request_id = p_delivery_request_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF v_request.status <> 'PENDING'
     OR v_request.provider_egress_started_at IS NOT NULL
     OR v_request.provider_claimed_at IS NULL
     OR v_request.current_attempt_id IS DISTINCT FROM p_attempt_id
     OR v_request.provider_claim_epoch IS DISTINCT FROM p_fence_epoch
     OR v_request.provider_claim_expires_at IS NULL
     OR v_request.provider_claim_expires_at <= clock_timestamp() + interval '5 seconds'
     OR v_request.provider_claim_token_hash IS DISTINCT FROM encode(extensions.digest(p_claim_token, 'sha256'), 'hex')
     OR v_attempt.claim_token_hash IS DISTINCT FROM v_request.provider_claim_token_hash
     OR v_attempt.fence_epoch IS DISTINCT FROM p_fence_epoch
     OR v_attempt.lease_expires_at IS NULL
     OR v_attempt.lease_expires_at <= clock_timestamp() + interval '5 seconds'
     OR v_attempt.egress_started_at IS NOT NULL THEN
    RETURN false;
  END IF;

  -- Re-run the existing final authorization fence while the claim and attempt
  -- rows are locked. It rechecks the exact connection, profile snapshot,
  -- envelope fingerprint, consent/suppression and global egress controls.
  v_marked := henvalt.mark_mailersend_provider_egress_started(
    p_tenant_id, p_delivery_request_id
  );
  IF v_marked IS DISTINCT FROM true THEN
    RETURN false;
  END IF;

  UPDATE henvalt.delivery_attempts
     SET state = 'UNKNOWN',
         egress_started_at = clock_timestamp()
   WHERE id = p_attempt_id
     AND tenant_id = p_tenant_id
     AND delivery_request_id = p_delivery_request_id
     AND egress_started_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_ATTEMPT_EGRESS_MARK_RACE';
  END IF;

  INSERT INTO henvalt.delivery_attempt_events (
    tenant_id, delivery_request_id, attempt_id, event_key, event_type, detail
  ) VALUES (
    p_tenant_id, p_delivery_request_id, p_attempt_id,
    'egress:' || p_fence_epoch::text, 'EGRESS_BEGUN',
    jsonb_build_object('fence_epoch', p_fence_epoch)
  );

  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION henvalt.record_mailersend_delivery_result_v2(
  p_tenant_id uuid,
  p_delivery_request_id uuid,
  p_attempt_id uuid,
  p_provider text,
  p_provider_message_id text,
  p_provider_status_code integer,
  p_state henvalt.delivery_state,
  p_error_class text,
  p_retryable boolean,
  p_provider_response jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, extensions, pg_temp
AS $$
DECLARE
  v_intervention_id uuid;
  v_request henvalt.delivery_requests%ROWTYPE;
  v_attempt henvalt.delivery_attempts%ROWTYPE;
  v_stage text;
  v_attempt_id uuid;
  v_attempt_number integer;
  v_event_type text;
  v_event_key text;
  v_response_hash text;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL
     OR NULLIF(btrim(p_provider), '') IS NULL
     OR p_state IS NULL
     OR p_state NOT IN ('ACCEPTED','DELIVERED','FAILED','REJECTED','UNKNOWN') THEN
    RAISE EXCEPTION 'INVALID_MAILERSEND_RESULT_ARGUMENTS';
  END IF;

  v_stage := COALESCE(p_provider_response->>'henvalt_delivery_stage', '');
  IF v_stage NOT IN ('pre_provider','provider_egress') THEN
    RAISE EXCEPTION 'UNTRUSTED_DELIVERY_RESULT_STAGE';
  END IF;
  IF v_stage = 'pre_provider' AND p_state NOT IN ('FAILED','REJECTED') THEN
    RAISE EXCEPTION 'PRE_PROVIDER_RESULT_MUST_BE_DEFINITIVE_FAILURE';
  END IF;
  IF v_stage = 'provider_egress' AND p_attempt_id IS NULL THEN
    RAISE EXCEPTION 'PROVIDER_OUTCOME_REQUIRES_ATTEMPT_ID';
  END IF;

  SELECT dr.intervention_id
    INTO v_intervention_id
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id AND dr.tenant_id = p_tenant_id;
  IF NOT FOUND OR v_intervention_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND';
  END IF;

  PERFORM 1
    FROM henvalt.recovery_interventions ri
   WHERE ri.id = v_intervention_id AND ri.tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_FOUND';
  END IF;

  SELECT *
    INTO v_request
    FROM henvalt.delivery_requests dr
   WHERE dr.id = p_delivery_request_id AND dr.tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND';
  END IF;

  IF p_attempt_id IS NULL THEN
    IF v_stage <> 'pre_provider' THEN
      RAISE EXCEPTION 'PRECLAIM_RESULT_NOT_ALLOWED';
    END IF;

    v_response_hash := encode(extensions.digest(COALESCE(p_provider_response,'{}'::jsonb)::text,'sha256'),'hex');
    v_event_key := 'preclaim:' || p_state::text || ':' || COALESCE(p_error_class,'none') || ':' || v_response_hash;
    SELECT e.attempt_id
      INTO v_attempt_id
      FROM henvalt.delivery_attempt_events e
     WHERE e.tenant_id = p_tenant_id
       AND e.delivery_request_id = p_delivery_request_id
       AND e.event_key = v_event_key;
    IF FOUND THEN
      RETURN v_attempt_id;
    END IF;

    IF v_request.status <> 'PENDING'
       OR v_request.provider_egress_started_at IS NOT NULL
       OR v_request.current_attempt_id IS NOT NULL THEN
      RAISE EXCEPTION 'PRECLAIM_RESULT_NOT_ALLOWED';
    END IF;

    SELECT COALESCE(MAX(a.attempt_number), 0) + 1
      INTO v_attempt_number
      FROM henvalt.delivery_attempts a
     WHERE a.tenant_id = p_tenant_id
       AND a.delivery_request_id = p_delivery_request_id;

    v_attempt_id := gen_random_uuid();
    INSERT INTO henvalt.delivery_attempts (
      id, tenant_id, delivery_request_id, attempt_number, provider,
      provider_message_id, provider_status_code, state, error_class,
      retryable, provider_response, shopify_connection_id, finalized_at
    ) VALUES (
      v_attempt_id, p_tenant_id, p_delivery_request_id, v_attempt_number,
      lower(p_provider), p_provider_message_id, p_provider_status_code,
      p_state, p_error_class, COALESCE(p_retryable,false),
      COALESCE(p_provider_response,'{}'::jsonb), v_request.shopify_connection_id,
      clock_timestamp()
    );
  ELSE
    SELECT *
      INTO v_attempt
      FROM henvalt.delivery_attempts a
     WHERE a.id = p_attempt_id
       AND a.tenant_id = p_tenant_id
       AND a.delivery_request_id = p_delivery_request_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'DELIVERY_ATTEMPT_NOT_FOUND';
    END IF;

    IF v_request.current_attempt_id IS DISTINCT FROM p_attempt_id THEN
      RAISE EXCEPTION 'DELIVERY_ATTEMPT_NOT_CURRENT';
    END IF;

    IF v_attempt.state = 'DELIVERED' AND p_state = 'ACCEPTED' THEN
      RETURN p_attempt_id;
    END IF;

    IF v_stage = 'pre_provider' THEN
      IF v_attempt.egress_started_at IS NOT NULL
         OR v_request.provider_egress_started_at IS NOT NULL
         OR v_request.status <> 'PENDING' THEN
        RAISE EXCEPTION 'PRE_PROVIDER_RESULT_AFTER_EGRESS';
      END IF;
    ELSE
      IF v_attempt.egress_started_at IS NULL
         OR v_request.provider_egress_started_at IS NULL THEN
        RAISE EXCEPTION 'PROVIDER_RESULT_WITHOUT_EGRESS_MARKER';
      END IF;
    END IF;

    v_response_hash := encode(extensions.digest(COALESCE(p_provider_response,'{}'::jsonb)::text,'sha256'),'hex');
    v_event_key := 'result:' || p_state::text || ':' ||
      COALESCE(p_provider_message_id,'none') || ':' || v_response_hash;

    IF EXISTS (
      SELECT 1 FROM henvalt.delivery_attempt_events e
       WHERE e.attempt_id = p_attempt_id AND e.event_key = v_event_key
    ) THEN
      RETURN p_attempt_id;
    END IF;

    IF v_stage = 'provider_egress'
       AND v_attempt.state IN ('ACCEPTED','DELIVERED','FAILED','REJECTED')
       AND v_attempt.state IS DISTINCT FROM p_state
       AND NOT (v_attempt.state = 'ACCEPTED' AND p_state = 'DELIVERED') THEN
      INSERT INTO henvalt.delivery_attempt_events (
        tenant_id, delivery_request_id, attempt_id, event_key, event_type, http_status, provider_message_id, detail
      ) VALUES (
        p_tenant_id, p_delivery_request_id, p_attempt_id,
        'conflict:' || v_response_hash, 'OUTCOME_CONFLICT',
        p_provider_status_code, p_provider_message_id,
        jsonb_build_object('previous_state',v_attempt.state::text,'new_state',p_state::text,'provider_response',COALESCE(p_provider_response,'{}'::jsonb))
      ) ON CONFLICT (attempt_id,event_key) DO NOTHING;

      UPDATE henvalt.delivery_attempts
         SET state = 'UNKNOWN',
             error_class = 'PROVIDER_OUTCOME_CONFLICT',
             retryable = false,
             provider_response = COALESCE(p_provider_response,'{}'::jsonb),
             finalized_at = clock_timestamp()
       WHERE id = p_attempt_id;

      UPDATE henvalt.delivery_requests
         SET status = 'UNKNOWN',
             provider_claimed_at = NULL,
             provider_claim_token_hash = NULL,
             provider_claim_expires_at = NULL,
             updated_at = clock_timestamp()
       WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id;

      RETURN p_attempt_id;
    END IF;

    v_event_type := CASE
      WHEN v_attempt.state = 'UNKNOWN' AND p_state IN ('ACCEPTED','DELIVERED','FAILED','REJECTED') THEN 'LATE_RESPONSE'
      WHEN p_state = 'ACCEPTED' THEN 'PROVIDER_ACCEPTED'
      WHEN p_state = 'DELIVERED' THEN 'PROVIDER_DELIVERED'
      WHEN p_state = 'UNKNOWN' THEN 'OUTCOME_AMBIGUOUS'
      WHEN p_state = 'REJECTED' THEN 'REJECTED_PERMANENT'
      WHEN p_retryable THEN 'REJECTED_RETRYABLE'
      ELSE 'REJECTED_PERMANENT'
    END;

    UPDATE henvalt.delivery_attempts
       SET state = p_state,
           provider_message_id = p_provider_message_id,
           provider_status_code = p_provider_status_code,
           error_class = p_error_class,
           retryable = COALESCE(p_retryable,false),
           provider_response = COALESCE(p_provider_response,'{}'::jsonb),
           finalized_at = clock_timestamp()
     WHERE id = p_attempt_id;

    v_attempt_id := p_attempt_id;
  END IF;

  IF p_attempt_id IS NULL THEN
    v_response_hash := encode(extensions.digest(COALESCE(p_provider_response,'{}'::jsonb)::text,'sha256'),'hex');
    v_event_key := 'preclaim:' || p_state::text || ':' || COALESCE(p_error_class,'none') || ':' || v_response_hash;
    v_event_type := CASE
      WHEN p_state = 'REJECTED' THEN 'REJECTED_PERMANENT'
      WHEN p_error_class ILIKE '%CREDENTIAL%' THEN 'CREDENTIAL_FAILED'
      ELSE 'PRE_EGRESS_FAILED'
    END;
  END IF;

  INSERT INTO henvalt.delivery_attempt_events (
    tenant_id, delivery_request_id, attempt_id, event_key, event_type,
    http_status, provider_message_id, detail
  ) VALUES (
    p_tenant_id, p_delivery_request_id, v_attempt_id, v_event_key, v_event_type,
    p_provider_status_code, p_provider_message_id,
    jsonb_build_object('state',p_state::text,'error_class',p_error_class,'retryable',COALESCE(p_retryable,false),'provider_response',COALESCE(p_provider_response,'{}'::jsonb))
  ) ON CONFLICT (attempt_id,event_key) DO NOTHING;

  UPDATE henvalt.delivery_requests
     SET status = p_state,
         provider_message_id = p_provider_message_id,
         current_attempt_id = v_attempt_id,
         provider_claimed_at = NULL,
         provider_claim_token_hash = NULL,
         provider_claim_expires_at = NULL,
         updated_at = clock_timestamp()
   WHERE id = p_delivery_request_id AND tenant_id = p_tenant_id
     AND (v_stage = 'provider_egress' OR status = 'PENDING');

  IF p_state IN ('ACCEPTED','DELIVERED') THEN
    UPDATE henvalt.recovery_interventions
       SET status = CASE WHEN p_state = 'DELIVERED' THEN 'DELIVERED'::henvalt.intervention_status ELSE 'SENT'::henvalt.intervention_status END,
           sent_at = COALESCE(sent_at, clock_timestamp()),
           delivered_at = CASE WHEN p_state = 'DELIVERED' THEN COALESCE(delivered_at,clock_timestamp()) ELSE delivered_at END,
           updated_at = clock_timestamp()
     WHERE id = v_intervention_id AND tenant_id = p_tenant_id;
  ELSIF p_state IN ('FAILED','REJECTED') THEN
    UPDATE henvalt.recovery_interventions
       SET status = 'FAILED', updated_at = clock_timestamp()
     WHERE id = v_intervention_id AND tenant_id = p_tenant_id AND status = 'SENDING';
  END IF;

  RETURN v_attempt_id;
END;
$$;

CREATE OR REPLACE FUNCTION henvalt.reap_stale_mailersend_delivery_claims(
  p_limit integer DEFAULT 100
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $$
DECLARE
  v_candidate record;
  v_request henvalt.delivery_requests%ROWTYPE;
  v_attempt henvalt.delivery_attempts%ROWTYPE;
  v_count integer := 0;
BEGIN
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'INVALID_REAPER_LIMIT';
  END IF;

  FOR v_candidate IN
    SELECT dr.id, dr.tenant_id, dr.intervention_id
      FROM henvalt.recovery_interventions ri
      JOIN henvalt.delivery_requests dr
        ON dr.intervention_id = ri.id AND dr.tenant_id = ri.tenant_id
     WHERE dr.status = 'PENDING'
       AND dr.provider_claim_expires_at IS NOT NULL
       AND dr.provider_claim_expires_at <= clock_timestamp()
       AND dr.provider_egress_started_at IS NULL
       AND dr.current_attempt_id IS NOT NULL
     ORDER BY dr.provider_claim_expires_at, dr.id
     LIMIT p_limit
  LOOP
    PERFORM 1
      FROM henvalt.recovery_interventions ri
     WHERE ri.id = v_candidate.intervention_id
       AND ri.tenant_id = v_candidate.tenant_id
     FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
      CONTINUE;
    END IF;

    SELECT *
      INTO v_request
      FROM henvalt.delivery_requests dr
     WHERE dr.id = v_candidate.id
       AND dr.tenant_id = v_candidate.tenant_id
     FOR UPDATE SKIP LOCKED;
    IF NOT FOUND
       OR v_request.status <> 'PENDING'
       OR v_request.provider_egress_started_at IS NOT NULL
       OR v_request.provider_claim_expires_at IS NULL
       OR v_request.provider_claim_expires_at > clock_timestamp()
       OR v_request.current_attempt_id IS NULL THEN
      CONTINUE;
    END IF;

    SELECT *
      INTO v_attempt
      FROM henvalt.delivery_attempts a
     WHERE a.id = v_request.current_attempt_id
       AND a.tenant_id = v_request.tenant_id
       AND a.delivery_request_id = v_request.id
     FOR UPDATE;
    IF NOT FOUND OR v_attempt.egress_started_at IS NOT NULL THEN
      CONTINUE;
    END IF;

    UPDATE henvalt.delivery_attempts
       SET state = 'FAILED',
           error_class = 'PRE_EGRESS_CLAIM_EXPIRED',
           retryable = true,
           provider_response = jsonb_build_object(
             'henvalt_delivery_stage','pre_provider',
             'reason','CLAIM_LEASE_EXPIRED_BEFORE_EGRESS'
           ),
           finalized_at = clock_timestamp()
     WHERE id = v_attempt.id;

    UPDATE henvalt.delivery_requests
       SET status = 'FAILED',
           provider_claimed_at = NULL,
           provider_claim_token_hash = NULL,
           provider_claim_expires_at = NULL,
           updated_at = clock_timestamp()
     WHERE id = v_request.id AND tenant_id = v_request.tenant_id;

    UPDATE henvalt.recovery_interventions
       SET status = 'FAILED', updated_at = clock_timestamp()
     WHERE id = v_candidate.intervention_id
       AND tenant_id = v_candidate.tenant_id
       AND status = 'SENDING';

    INSERT INTO henvalt.delivery_attempt_events (
      tenant_id, delivery_request_id, attempt_id, event_key, event_type, detail
    ) VALUES (
      v_request.tenant_id, v_request.id, v_attempt.id,
      'lease-expired-pre:' || v_attempt.fence_epoch::text,
      'LEASE_EXPIRED_PRE',
      jsonb_build_object('lease_expires_at',v_attempt.lease_expires_at)
    ) ON CONFLICT (attempt_id,event_key) DO NOTHING;

    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$$;

-- Pin owners and privileges; RPCs are the only write path.
ALTER FUNCTION henvalt.claim_mailersend_delivery_v2(uuid,uuid,text,integer) OWNER TO postgres;
ALTER FUNCTION henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer) OWNER TO postgres;
ALTER FUNCTION henvalt.record_mailersend_delivery_result_v2(uuid,uuid,uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) OWNER TO postgres;
ALTER FUNCTION henvalt.reap_stale_mailersend_delivery_claims(integer) OWNER TO postgres;

REVOKE ALL ON FUNCTION henvalt.claim_mailersend_delivery_v2(uuid,uuid,text,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION henvalt.record_mailersend_delivery_result_v2(uuid,uuid,uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION henvalt.reap_stale_mailersend_delivery_claims(integer) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.claim_mailersend_delivery_v2(uuid,uuid,text,integer) TO service_role;
GRANT EXECUTE ON FUNCTION henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer) TO service_role;
GRANT EXECUTE ON FUNCTION henvalt.record_mailersend_delivery_result_v2(uuid,uuid,uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION henvalt.reap_stale_mailersend_delivery_claims(integer) TO service_role;
