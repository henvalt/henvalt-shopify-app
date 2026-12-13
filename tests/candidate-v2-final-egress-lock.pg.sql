\set ON_ERROR_STOP on

-- Isolated production-shaped fixture for the v2 final-egress function patch.
-- This is a disposable PostgreSQL CI database, never a connected Supabase DB.
CREATE SCHEMA IF NOT EXISTS henvalt;
CREATE SCHEMA IF NOT EXISTS extensions;

ALTER TABLE henvalt.delivery_requests
  ADD COLUMN IF NOT EXISTS current_attempt_id uuid,
  ADD COLUMN IF NOT EXISTS provider_claim_epoch bigint,
  ADD COLUMN IF NOT EXISTS provider_claim_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS provider_claim_token_hash text;

ALTER TABLE henvalt.delivery_attempts
  ADD COLUMN IF NOT EXISTS claim_token_hash text,
  ADD COLUMN IF NOT EXISTS fence_epoch bigint,
  ADD COLUMN IF NOT EXISTS lease_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS egress_started_at timestamptz;

CREATE TABLE henvalt.delivery_attempt_events (
  tenant_id uuid,
  delivery_request_id uuid,
  attempt_id uuid,
  event_key text,
  event_type text,
  detail jsonb
);

CREATE OR REPLACE FUNCTION henvalt.renew_delivery_retry_job_lease(uuid,uuid,uuid,text,integer)
RETURNS boolean LANGUAGE sql AS $$ SELECT true $$;

CREATE TABLE IF NOT EXISTS henvalt.v2_test_suppressions (
  tenant_id uuid NOT NULL,
  email_normalized text NOT NULL,
  PRIMARY KEY (tenant_id, email_normalized)
);

CREATE OR REPLACE FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid,uuid)
RETURNS boolean
LANGUAGE plpgsql
AS $function$
DECLARE
  v_email text;
BEGIN
  SELECT lower(btrim(dr.recipient_reference))
    INTO v_email
    FROM henvalt.delivery_requests dr
   WHERE dr.id = $2 AND dr.tenant_id = $1;

  IF v_email IS NULL OR EXISTS (
    SELECT 1 FROM henvalt.v2_test_suppressions s
     WHERE s.tenant_id = $1 AND s.email_normalized = v_email
  ) THEN
    RETURN false;
  END IF;
  RETURN true;
END;
$function$;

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
AS $function$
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
$function$;

\ir ../supabase/migrations/20261207150000_v2_mailersend_final_egress_identity_lock.sql
\ir ../supabase/migrations/20261207160000_mailersend_monthly_email_reservations.sql

-- A stable created_at fallback must keep the same 30-day cycle across a
-- calendar-month boundary when activated_at is NULL.
DO $stable_cycle_anchor$
DECLARE
  v_definition text;
  v_anchor timestamptz := '2026-01-01 00:00:00+00';
  v_reservation timestamptz := '2026-01-31 12:00:00+00';
  v_before timestamptz := '2026-01-31 12:00:00+00';
  v_after timestamptz := '2026-02-01 00:01:00+00';
  v_before_start timestamptz;
  v_after_start timestamptz;
BEGIN
  SELECT pg_get_functiondef(
    'henvalt.assert_mailersend_delivery_entitlement(uuid)'::regprocedure
  ) INTO v_definition;

  IF position('COALESCE(v_account.activated_at, v_account.created_at)' IN v_definition)=0
     OR position('COALESCE(v_account.activated_at, date_trunc' IN v_definition)>0 THEN
    RAISE EXCEPTION 'ASSERT_NULL_ACTIVATION_USES_STABLE_ACCOUNT_CREATION_ANCHOR';
  END IF;

  v_before_start := v_anchor
    + floor(greatest(0,extract(epoch FROM (v_before-v_anchor))/2592000))*interval '30 days';
  v_after_start := v_anchor
    + floor(greatest(0,extract(epoch FROM (v_after-v_anchor))/2592000))*interval '30 days';

  IF v_before_start IS DISTINCT FROM v_after_start
     OR v_reservation < v_after_start
     OR v_reservation >= v_after_start + interval '30 days' THEN
    RAISE EXCEPTION 'ASSERT_MONTH_BOUNDARY_DROPPED_RECENT_RESERVATION: before %, after %',
      v_before_start,v_after_start;
  END IF;
END;
$stable_cycle_anchor$;


-- Seed a deterministic v2 delivery request and attempt for the two-session race.
INSERT INTO henvalt.recovery_interventions (id, tenant_id, status, delivery_frozen_at)
VALUES (
  '00000000-0000-0000-0000-000000000014',
  '00000000-0000-0000-0000-000000000001',
  'SENDING',
  NULL
)
ON CONFLICT (id) DO UPDATE SET status='SENDING', delivery_frozen_at=NULL;

INSERT INTO henvalt.delivery_requests (
  id, tenant_id, intervention_id, recipient_reference, status,
  provider_claimed_at, provider_egress_started_at, channel, provider,
  current_attempt_id, provider_claim_epoch, provider_claim_expires_at,
  provider_claim_token_hash
) VALUES (
  '00000000-0000-0000-0000-000000000015',
  '00000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000014',
  'v2-egress-race@example.test',
  'PENDING',
  clock_timestamp(),
  NULL,
  'EMAIL',
  'mailersend',
  '00000000-0000-0000-0000-000000000016',
  1,
  clock_timestamp() + interval '5 minutes',
  encode(extensions.digest('v2-race-claim-token', 'sha256'), 'hex')
)
ON CONFLICT (id) DO UPDATE SET
  intervention_id=EXCLUDED.intervention_id,
  recipient_reference=EXCLUDED.recipient_reference,
  status='PENDING',
  provider_claimed_at=clock_timestamp(),
  provider_egress_started_at=NULL,
  channel='EMAIL',
  provider='mailersend',
  current_attempt_id=EXCLUDED.current_attempt_id,
  provider_claim_epoch=1,
  provider_claim_expires_at=clock_timestamp()+interval '5 minutes',
  provider_claim_token_hash=EXCLUDED.provider_claim_token_hash;

INSERT INTO henvalt.delivery_attempts (
  id, tenant_id, delivery_request_id, attempt_number, provider,
  provider_message_id, provider_status_code, state, error_class,
  retryable, provider_response, claim_token_hash,
  fence_epoch, lease_expires_at, egress_started_at
) VALUES (
  '00000000-0000-0000-0000-000000000016',
  '00000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000015',
  1, 'mailersend', NULL, NULL, 'PENDING', NULL,
  false, '{}'::jsonb,
  encode(extensions.digest('v2-race-claim-token', 'sha256'), 'hex'),
  1,
  clock_timestamp() + interval '5 minutes',
  NULL
)
ON CONFLICT (id) DO UPDATE SET
  attempt_number=1,
  provider='mailersend',
  provider_message_id=NULL,
  provider_status_code=NULL,
  state='PENDING',
  error_class=NULL,
  retryable=false,
  provider_response='{}'::jsonb,
  claim_token_hash=EXCLUDED.claim_token_hash,
  fence_epoch=1,
  lease_expires_at=clock_timestamp()+interval '5 minutes',
  egress_started_at=NULL;

DO $assert$
DECLARE
  v_definition text;
  v_lock_pos integer;
  v_parent_lookup_pos integer;
  v_parent_lock_pos integer;
  v_retry_renew_pos integer;
BEGIN
  SELECT pg_get_functiondef(
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)'::regprocedure
  ) INTO v_definition;

  v_lock_pos := position('lock_customer_communication_identity' IN v_definition);
  v_retry_renew_pos := position('renew_delivery_retry_job_lease' IN v_definition);
  IF position('henvalt:mailer-send-global-eligibility' IN v_definition) = 0
     OR position('henvalt:mailer-send-tenant:' IN v_definition) = 0
     OR position('pg_advisory_xact_lock_shared' IN v_definition) = 0
     OR NOT (
       position('henvalt:mailer-send-global-eligibility' IN v_definition)
       < position('henvalt:mailer-send-tenant:' IN v_definition)
       AND position('henvalt:mailer-send-tenant:' IN v_definition)
       < v_lock_pos
     ) THEN
    RAISE EXCEPTION 'ASSERT_V2_FINAL_EGRESS_GLOBAL_TENANT_RECIPIENT_LOCK_ORDER_MISSING';
  END IF;
  v_parent_lookup_pos := position('SELECT dr.intervention_id' IN v_definition);
  v_parent_lock_pos := position('FOR UPDATE' IN v_definition);

  IF v_lock_pos = 0 OR v_parent_lookup_pos = 0 OR v_parent_lock_pos = 0
     OR v_retry_renew_pos = 0
     OR NOT (v_lock_pos < v_retry_renew_pos AND v_retry_renew_pos < v_parent_lookup_pos
             AND v_parent_lookup_pos < v_parent_lock_pos) THEN
    RAISE EXCEPTION 'ASSERT_V2_FINAL_EGRESS_RECIPIENT_LOCK_ORDER_MISSING';
  END IF;

  IF position('dr.recipient_reference' IN v_definition) = 0
     OR position('mark_mailersend_provider_egress_started' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'ASSERT_V2_FINAL_EGRESS_IDENTITY_OR_MARKER_MISSING';
  END IF;
END;
$assert$;

SELECT 'PASS: v2 final-egress candidate migration applies and orders recipient lock before lifecycle row locks.' AS result;


-- Emulate production's attempt-state usage measurement trigger. The v2
-- final-egress transaction already holds a shared tenant advisory lock; the
-- measurement trigger must take the billing-account row lock, not upgrade that
-- advisory lock to exclusive.
CREATE OR REPLACE FUNCTION henvalt.test_measure_email_usage_after_attempt()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
  IF NEW.state='UNKNOWN' THEN
    INSERT INTO henvalt.email_usage_measurements(
      tenant_id,delivery_attempt_id,billable_units
    ) VALUES (NEW.tenant_id,NEW.id,1);
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS test_measure_email_usage_after_attempt
  ON henvalt.delivery_attempts;
CREATE TRIGGER test_measure_email_usage_after_attempt
AFTER UPDATE OF state ON henvalt.delivery_attempts
FOR EACH ROW
EXECUTE FUNCTION henvalt.test_measure_email_usage_after_attempt();

DO $v2_usage_measurement$
DECLARE
  v_ok boolean;
  v_state text;
  v_guard text;
  v_billing_guard text;
  v_billing_trigger_count integer;
BEGIN
  SELECT pg_get_functiondef(
    'henvalt.guard_tenant_mailersend_egress()'::regprocedure
  ) INTO v_guard;
  IF position('pg_advisory_xact_lock' IN v_guard)=0
     OR position('henvalt:mailer-send-usage-reservation:' IN v_guard)=0
     OR position('lock_tenant_mailersend_egress' IN v_guard)>0 THEN
    RAISE EXCEPTION 'ASSERT_USAGE_MEASUREMENT_GUARD_USES_RESERVATION_LOCK';
  END IF;

  SELECT count(*) INTO v_billing_trigger_count
    FROM pg_trigger
   WHERE tgrelid='henvalt.billing_accounts'::regclass
     AND tgname='billing_accounts_mailersend_egress_lock'
     AND NOT tgisinternal;
  SELECT pg_get_functiondef(
    'henvalt.guard_billing_account_mailersend_egress()'::regprocedure
  ) INTO v_billing_guard;
  IF v_billing_trigger_count<>1
     OR position('henvalt.lock_tenant_mailersend_egress' IN v_billing_guard)=0 THEN
    RAISE EXCEPTION 'ASSERT_DIRECT_BILLING_ACCOUNT_WRITES_ARE_TENANT_LOCKED';
  END IF;

  v_ok := henvalt.begin_mailersend_delivery_egress_v2(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000015',
    '00000000-0000-0000-0000-000000000016',
    'v2-race-claim-token',
    1,
    NULL,NULL,NULL
  );
  IF v_ok IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'ASSERT_V2_EGRESS_WITH_ATTEMPT_USAGE_MEASUREMENT_FAILED';
  END IF;

  SELECT state INTO v_state
    FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000015';
  IF v_state IS DISTINCT FROM 'RESERVED' THEN
    RAISE EXCEPTION 'ASSERT_V2_IN_FLIGHT_ATTEMPT_RESERVATION_NOT_HELD';
  END IF;

  DELETE FROM henvalt.email_usage_measurements;
  DELETE FROM henvalt.mailersend_email_usage_reservations;
  UPDATE henvalt.delivery_attempts
     SET state='PENDING', egress_started_at=NULL
   WHERE id='00000000-0000-0000-0000-000000000016';
  DROP TRIGGER test_measure_email_usage_after_attempt
    ON henvalt.delivery_attempts;
END;
$v2_usage_measurement$;

DO $reservation_acceptance$
DECLARE
  v_first boolean;
  v_second boolean;
  v_state text;
  v_count integer;
BEGIN
  UPDATE henvalt.billing_accounts
     SET status='ACTIVE', monthly_email_limit=1, usage_cap_amount=100000
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';
  UPDATE henvalt.delivery_requests
     SET status='UNKNOWN', provider_claimed_at=NULL, provider_egress_started_at=NULL
   WHERE id='00000000-0000-0000-0000-000000000015';
  DELETE FROM henvalt.email_usage_measurements;
  DELETE FROM henvalt.mailersend_email_usage_reservations;

  INSERT INTO henvalt.delivery_requests(
    id,tenant_id,intervention_id,opportunity_id,recipient_reference,status,
    provider_claimed_at,channel,provider,generation_number,provider_egress_started_at
  ) VALUES (
    '00000000-0000-0000-0000-000000000017',
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000014',
    NULL,'second-reservation@example.test','UNKNOWN',NULL,'EMAIL','mailersend',1,NULL
  ) ON CONFLICT(id) DO NOTHING;

  v_first := henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000015'
  );
  v_second := henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000017'
  );
  IF v_first IS DISTINCT FROM true OR v_second IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'ASSERT_MONTHLY_EMAIL_RESERVATION_CAP_FAILED: %, %',v_first,v_second;
  END IF;

  SELECT count(*) INTO v_count
    FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND state='RESERVED';
  IF v_count<>1 THEN RAISE EXCEPTION 'ASSERT_ONE_IN_FLIGHT_RESERVATION_EXPECTED: %',v_count; END IF;

  -- The attempt measurement replaces, rather than doubles, its reservation.
  INSERT INTO henvalt.email_usage_measurements(
    tenant_id,delivery_attempt_id,billable_units
  ) VALUES (
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000016',1
  );
  PERFORM henvalt.record_delivery_result(
    '00000000-0000-0000-0000-000000000015',
    'mailersend','reservation-accepted',202,'ACCEPTED',NULL,false,'{}'::jsonb
  );
  SELECT state INTO v_state
    FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id='00000000-0000-0000-0000-000000000001'
     AND delivery_request_id='00000000-0000-0000-0000-000000000015';
  IF v_state IS DISTINCT FROM 'CONSUMED' THEN
    RAISE EXCEPTION 'ASSERT_RESERVATION_NOT_CONSUMED_BY_RESULT_RECORDING';
  END IF;

  v_first := henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000015'
  );
  v_second := henvalt.reserve_mailersend_email_usage_slot(
    '00000000-0000-0000-0000-000000000001',
    '00000000-0000-0000-0000-000000000017'
  );
  IF v_first IS DISTINCT FROM false OR v_second IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'ASSERT_CONSUMED_USAGE_REMAINS_COUNTED: %, %',v_first,v_second;
  END IF;

  -- Leave the shared production-shaped fixture clean for the independent
  -- two-session writer/egress race suite that runs next.
  DELETE FROM henvalt.email_usage_measurements;
  DELETE FROM henvalt.mailersend_email_usage_reservations;
  UPDATE henvalt.billing_accounts SET monthly_email_limit=2000
   WHERE tenant_id='00000000-0000-0000-0000-000000000001';
END;
$reservation_acceptance$;
