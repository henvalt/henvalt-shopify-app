\set ON_ERROR_STOP on
BEGIN;

-- The sender-snapshot PG17 test has already created the isolated tenant,
-- connection, sender profile, provider configuration, vault token and message.
-- Reuse that fixture but create fresh delivery requests for lease scenarios.

UPDATE henvalt.recovery_interventions
   SET status='SENDING', sent_at=NULL, delivered_at=NULL, updated_at=clock_timestamp()
 WHERE id='99999999-9999-4999-8999-999999999999';

INSERT INTO henvalt.delivery_requests(
  id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
  recipient_reference,idempotency_key,status,provider,delivery_mode,
  message_reference,shopify_connection_id
) VALUES (
  '50505050-5050-4050-8050-505050505050',
  '11111111-1111-4111-8111-111111111111',
  '99999999-9999-4999-8999-999999999999',
  'ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  'EMAIL','buyer@example.test','claim-lease-expiry-test','PENDING',
  'mailersend','HENVALT_MANAGED',
  '13131313-1313-4313-8313-131313131313',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);

DO $assert$
DECLARE
  v_auth jsonb;
  v_claim jsonb;
  v_attempt uuid;
  v_token text;
  v_epoch bigint;
  v_reaped integer;
  v_begin boolean;
  v_req henvalt.delivery_requests%ROWTYPE;
  v_attempt_row henvalt.delivery_attempts%ROWTYPE;
BEGIN
  v_auth := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '50505050-5050-4050-8050-505050505050',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'claim-lease-expiry-test'
  );
  IF COALESCE((v_auth->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Lease fixture authorization failed: %',v_auth;
  END IF;

  v_claim := henvalt.claim_mailersend_delivery_v2(
    '11111111-1111-4111-8111-111111111111',
    '50505050-5050-4050-8050-505050505050',
    'edge-test-lease-expiry',
    120
  );
  v_attempt := (v_claim->>'attempt_id')::uuid;
  v_token := v_claim->>'claim_token';
  v_epoch := (v_claim->>'fence_epoch')::bigint;
  IF v_claim->>'provider_token' <> 'synthetic-mailersend-token'
     OR v_attempt IS NULL OR length(v_token) <> 64 OR v_epoch <> 1 THEN
    RAISE EXCEPTION 'Fenced claim response invalid: %',v_claim;
  END IF;

  SELECT * INTO v_req FROM henvalt.delivery_requests
   WHERE id='50505050-5050-4050-8050-505050505050';
  SELECT * INTO v_attempt_row FROM henvalt.delivery_attempts WHERE id=v_attempt;
  IF v_req.status <> 'PENDING'
     OR v_req.provider_egress_started_at IS NOT NULL
     OR v_req.current_attempt_id <> v_attempt
     OR v_req.provider_claim_token_hash IS NULL
     OR v_req.provider_claim_expires_at IS NULL
     OR v_attempt_row.state <> 'PENDING'
     OR v_attempt_row.egress_started_at IS NOT NULL
     OR v_attempt_row.claim_token_hash <> v_req.provider_claim_token_hash THEN
    RAISE EXCEPTION 'Claim must remain pre-egress and bind one immutable attempt';
  END IF;

  v_begin := henvalt.begin_mailersend_delivery_egress_v2(
    '11111111-1111-4111-8111-111111111111',
    '50505050-5050-4050-8050-505050505050',
    v_attempt,
    repeat('b',64),
    v_epoch,
    NULL,NULL,NULL
  );
  IF v_begin IS TRUE THEN RAISE EXCEPTION 'Wrong claim token unexpectedly passed egress'; END IF;

  -- Expire only the request lease. The attempt identity itself is immutable.
  UPDATE henvalt.delivery_requests
     SET provider_claim_expires_at=clock_timestamp()-interval '1 second'
   WHERE id='50505050-5050-4050-8050-505050505050';

  v_reaped := henvalt.reap_stale_mailersend_delivery_claims(10);
  IF v_reaped <> 1 THEN RAISE EXCEPTION 'Expected exactly one pre-egress claim to be reaped, got %',v_reaped; END IF;

  SELECT * INTO v_req FROM henvalt.delivery_requests
   WHERE id='50505050-5050-4050-8050-505050505050';
  SELECT * INTO v_attempt_row FROM henvalt.delivery_attempts WHERE id=v_attempt;
  IF v_req.status <> 'FAILED'
     OR v_req.provider_claimed_at IS NOT NULL
     OR v_req.provider_claim_token_hash IS NOT NULL
     OR v_req.provider_claim_expires_at IS NOT NULL
     OR v_req.provider_egress_started_at IS NOT NULL
     OR v_attempt_row.state <> 'FAILED'
     OR v_attempt_row.error_class <> 'PRE_EGRESS_CLAIM_EXPIRED'
     OR v_attempt_row.egress_started_at IS NOT NULL
     OR NOT EXISTS (
       SELECT 1 FROM henvalt.delivery_attempt_events
        WHERE attempt_id=v_attempt AND event_type='LEASE_EXPIRED_PRE'
     ) THEN
    RAISE EXCEPTION 'Expired pre-egress claim was not safely fenced and finalized';
  END IF;

  v_begin := henvalt.begin_mailersend_delivery_egress_v2(
    '11111111-1111-4111-8111-111111111111',
    '50505050-5050-4050-8050-505050505050',
    v_attempt,
    v_token,
    v_epoch,
    NULL,NULL,NULL
  );
  IF v_begin IS TRUE THEN RAISE EXCEPTION 'Reaped stale worker unexpectedly began egress'; END IF;
END
$assert$;

-- A second request proves that a lease expiring after egress does not cause an
-- automatic resend, and that late provider evidence can still finalize it.
UPDATE henvalt.recovery_interventions
   SET status='SENDING', sent_at=NULL, delivered_at=NULL, updated_at=clock_timestamp()
 WHERE id='99999999-9999-4999-8999-999999999999';

INSERT INTO henvalt.delivery_requests(
  id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
  recipient_reference,idempotency_key,status,provider,delivery_mode,
  message_reference,shopify_connection_id
) VALUES (
  '60606060-6060-4060-8060-606060606060',
  '11111111-1111-4111-8111-111111111111',
  '99999999-9999-4999-8999-999999999999',
  'ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  'EMAIL','buyer@example.test','claim-lease-late-response-test','PENDING',
  'mailersend','HENVALT_MANAGED',
  '13131313-1313-4313-8313-131313131313',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);

DO $assert$
DECLARE
  v_auth jsonb;
  v_claim jsonb;
  v_attempt uuid;
  v_token text;
  v_epoch bigint;
  v_begin boolean;
  v_reaped integer;
  v_recorded uuid;
  v_events_before integer;
  v_events_after integer;
  v_req henvalt.delivery_requests%ROWTYPE;
BEGIN
  v_auth := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'claim-lease-late-response-test'
  );
  IF COALESCE((v_auth->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Late response fixture authorization failed: %',v_auth;
  END IF;

  v_claim := henvalt.claim_mailersend_delivery_v2(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    'edge-test-late-response',
    120
  );
  v_attempt := (v_claim->>'attempt_id')::uuid;
  v_token := v_claim->>'claim_token';
  v_epoch := (v_claim->>'fence_epoch')::bigint;

  v_begin := henvalt.begin_mailersend_delivery_egress_v2(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    v_attempt,
    v_token,
    v_epoch,
    NULL,NULL,NULL
  );
  IF v_begin IS DISTINCT FROM true THEN RAISE EXCEPTION 'Valid fenced egress was rejected'; END IF;

  SELECT * INTO v_req FROM henvalt.delivery_requests
   WHERE id='60606060-6060-4060-8060-606060606060';
  IF v_req.status <> 'UNKNOWN' OR v_req.provider_egress_started_at IS NULL THEN
    RAISE EXCEPTION 'Egress did not atomically set UNKNOWN and durable marker';
  END IF;

  UPDATE henvalt.delivery_requests
     SET provider_claim_expires_at=clock_timestamp()-interval '1 second'
   WHERE id='60606060-6060-4060-8060-606060606060';
  v_reaped := henvalt.reap_stale_mailersend_delivery_claims(10);
  IF v_reaped <> 0 THEN RAISE EXCEPTION 'Post-egress request must never be reaped for resend'; END IF;

  v_recorded := henvalt.record_mailersend_delivery_result_v2(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    v_attempt,
    'mailersend',
    'synthetic-late-provider-message',
    202,
    'ACCEPTED'::henvalt.delivery_state,
    NULL,
    false,
    '{"henvalt_delivery_stage":"provider_egress","accepted":true}'::jsonb
  );
  IF v_recorded <> v_attempt THEN RAISE EXCEPTION 'Late provider response did not reconcile to original attempt'; END IF;

  SELECT count(*) INTO v_events_before FROM henvalt.delivery_attempt_events WHERE attempt_id=v_attempt;
  PERFORM henvalt.record_mailersend_delivery_result_v2(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    v_attempt,
    'mailersend',
    'synthetic-late-provider-message',
    202,
    'ACCEPTED'::henvalt.delivery_state,
    NULL,
    false,
    '{"henvalt_delivery_stage":"provider_egress","accepted":true}'::jsonb
  );
  SELECT count(*) INTO v_events_after FROM henvalt.delivery_attempt_events WHERE attempt_id=v_attempt;
  IF v_events_after <> v_events_before THEN
    RAISE EXCEPTION 'Duplicate provider result created a duplicate attempt event';
  END IF;

  PERFORM henvalt.record_mailersend_delivery_result_v2(
    '11111111-1111-4111-8111-111111111111',
    '60606060-6060-4060-8060-606060606060',
    v_attempt,
    'mailersend',
    'synthetic-late-provider-message',
    200,
    'DELIVERED'::henvalt.delivery_state,
    NULL,
    false,
    '{"henvalt_delivery_stage":"provider_egress","event":"delivered"}'::jsonb
  );
  SELECT * INTO v_req FROM henvalt.delivery_requests
   WHERE id='60606060-6060-4060-8060-606060606060';
  IF v_req.status <> 'DELIVERED' THEN RAISE EXCEPTION 'Accepted-to-delivered progression was rejected'; END IF;

  BEGIN
    UPDATE henvalt.delivery_attempt_events
       SET detail='{}'::jsonb
     WHERE attempt_id=v_attempt;
    RAISE EXCEPTION 'Append-only attempt event unexpectedly allowed UPDATE';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'DELIVERY_ATTEMPT_EVENTS_APPEND_ONLY' THEN RAISE; END IF;
  END;

  BEGIN
    DELETE FROM henvalt.delivery_attempts WHERE id=v_attempt;
    RAISE EXCEPTION 'Durable attempt unexpectedly allowed DELETE';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'DELIVERY_ATTEMPTS_APPEND_ONLY' THEN RAISE; END IF;
  END;
END
$assert$;

-- A pre-claim failure is idempotent even when the first RPC committed and its
-- response was lost before n8n received the attempt ID.
UPDATE henvalt.recovery_interventions
   SET status='SENDING', sent_at=NULL, delivered_at=NULL, updated_at=clock_timestamp()
 WHERE id='99999999-9999-4999-8999-999999999999';

INSERT INTO henvalt.delivery_requests(
  id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
  recipient_reference,idempotency_key,status,provider,delivery_mode,
  message_reference,shopify_connection_id
) VALUES (
  '70707070-7070-4070-8070-707070707070',
  '11111111-1111-4111-8111-111111111111',
  '99999999-9999-4999-8999-999999999999',
  'ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  'EMAIL','buyer@example.test','claim-lease-preclaim-idempotency','PENDING',
  'mailersend','HENVALT_MANAGED',
  '13131313-1313-4313-8313-131313131313',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);

DO $assert$
DECLARE
  v_auth jsonb;
  v_attempt_1 uuid;
  v_attempt_2 uuid;
  v_count integer;
BEGIN
  v_auth := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '70707070-7070-4070-8070-707070707070',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'claim-lease-preclaim-idempotency'
  );
  IF COALESCE((v_auth->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Preclaim idempotency fixture authorization failed: %',v_auth;
  END IF;

  v_attempt_1 := henvalt.record_mailersend_delivery_result_v2(
    '11111111-1111-4111-8111-111111111111',
    '70707070-7070-4070-8070-707070707070',
    NULL,
    'mailersend',
    NULL,
    503,
    'FAILED'::henvalt.delivery_state,
    'CREDENTIAL_FAILURE',
    true,
    '{"henvalt_delivery_stage":"pre_provider","error":"credential_unavailable"}'::jsonb
  );
  v_attempt_2 := henvalt.record_mailersend_delivery_result_v2(
    '11111111-1111-4111-8111-111111111111',
    '70707070-7070-4070-8070-707070707070',
    NULL,
    'mailersend',
    NULL,
    503,
    'FAILED'::henvalt.delivery_state,
    'CREDENTIAL_FAILURE',
    true,
    '{"henvalt_delivery_stage":"pre_provider","error":"credential_unavailable"}'::jsonb
  );
  SELECT count(*) INTO v_count FROM henvalt.delivery_attempts
   WHERE delivery_request_id='70707070-7070-4070-8070-707070707070';
  IF v_attempt_1 IS NULL OR v_attempt_1 <> v_attempt_2 OR v_count <> 1 THEN
    RAISE EXCEPTION 'Repeated preclaim result was not idempotent';
  END IF;
END
$assert$;

SELECT 'fenced claim lease, pre-egress reaper, late-result reconciliation and idempotent attempt events passed' AS result;
ROLLBACK;
