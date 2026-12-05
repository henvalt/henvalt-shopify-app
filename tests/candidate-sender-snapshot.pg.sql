\set ON_ERROR_STOP on
\i tests/candidate-sender-snapshot-bootstrap.sql
\i supabase/migrations/20261204150000_authorize_delivery_on_exact_shopify_connection.sql
\i supabase/migrations/20261205160000_connection_scoped_sender_envelope.sql
\i supabase/migrations/20261205170000_bind_connection_scoped_sender_snapshot.sql

-- Give the tenant one verified provider account and two connection-specific
-- sender identities. The old tenant-wide identity remains active as a decoy.
UPDATE henvalt.provider_configs
   SET credentials_secret_ref='99999999-9999-4999-8999-999999999999',
       configuration='{"credential_validated":true,"verified_domain":"example.test"}'::jsonb,
       active=true, updated_at=now()
 WHERE id='55555555-5555-4555-8555-555555555555';
INSERT INTO vault.decrypted_secrets(id,decrypted_secret)
VALUES ('99999999-9999-4999-8999-999999999999','synthetic-mailersend-token');

INSERT INTO henvalt.shopify_sender_profiles(
 id,tenant_id,shopify_connection_id,profile,complete,postal_address_present,confirmed_at
) VALUES (
 '77777777-7777-4777-8777-777777777777',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
 '{"legal_business_name":"Store A Ltd","address_line_1":"1 Alpha Road","city":"London","country_code":"GB","contact_email":"reply@example.test"}',
 true,true,now()
);

INSERT INTO henvalt.sending_identities(
 id,tenant_id,shopify_connection_id,channel,active,sender_reference,
 provider_config_id,provider,delivery_mode,metadata,created_at,updated_at
) VALUES (
 '88888888-8888-4888-8888-888888888888',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
 'EMAIL',true,'sender@example.test',
 '55555555-5555-4555-8555-555555555555','mailersend','HENVALT_MANAGED',
 '{"reply_to":"reply@example.test","from_name":"ignored-tenant-name"}',now(),now()
);

UPDATE henvalt.messages
   SET body='<html><body>Recovery message. <a href="https://henvalt.com/unsubscribe/test">Unsubscribe</a></body></html>',
       metadata=jsonb_build_object('unsubscribe_url','https://henvalt.com/unsubscribe/test')
 WHERE id='33333333-3333-4333-8333-333333333333';

DO $assert$
DECLARE
  auth_result jsonb;
  token_value text;
  assertion_ok boolean;
  attempt_id uuid;
  req henvalt.delivery_requests%ROWTYPE;
BEGIN
  auth_result := henvalt.authorize_delivery_request(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '44444444-4444-4444-8444-444444444444',
    '22222222-2222-4222-8222-222222222222',
    '11111111-1111-4111-8111-111111111111',
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    'buyer@example.test',
    'idempotency-sender-snapshot-1'
  );

  IF COALESCE((auth_result->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Authorization failed: %',auth_result;
  END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='44444444-4444-4444-8444-444444444444';
  IF req.status <> 'PENDING'
     OR req.provider_claimed_at IS NOT NULL
     OR req.provider_egress_started_at IS NOT NULL
     OR req.sender_identity_id <> '88888888-8888-4888-8888-888888888888'
     OR req.sender_profile_id <> '77777777-7777-4777-8777-777777777777'
     OR req.sender_profile_version <> 1
     OR req.sender_envelope_sha256 IS NULL THEN
    RAISE EXCEPTION 'Authorization did not persist a PENDING immutable sender snapshot: %',row_to_json(req);
  END IF;

  token_value := henvalt.get_mailersend_token_for_delivery_legacy_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '44444444-4444-4444-8444-444444444444'
  );
  IF token_value <> 'synthetic-mailersend-token' THEN
    RAISE EXCEPTION 'Unexpected provider token result';
  END IF;

  assertion_ok := henvalt.assert_mailersend_delivery_envelope(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '44444444-4444-4444-8444-444444444444',
    auth_result->>'to',
    auth_result->>'from_email',
    auth_result->>'from_name',
    auth_result->>'reply_to',
    auth_result->>'subject',
    auth_result->>'html_body',
    auth_result->>'text_body'
  );
  IF assertion_ok IS NOT TRUE THEN
    RAISE EXCEPTION 'Exact sender envelope assertion failed: %',auth_result;
  END IF;

  IF henvalt.mark_mailersend_provider_egress_started(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '44444444-4444-4444-8444-444444444444'
  ) IS NOT TRUE THEN
    RAISE EXCEPTION 'Egress permit not granted';
  END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='44444444-4444-4444-8444-444444444444';
  IF req.status <> 'UNKNOWN' OR req.provider_egress_started_at IS NULL THEN
    RAISE EXCEPTION 'UNKNOWN was not coupled to the durable egress marker';
  END IF;

  attempt_id := henvalt.record_delivery_result(
    '44444444-4444-4444-8444-444444444444',
    'mailersend','synthetic-provider-message-1',202,
    'ACCEPTED'::henvalt.delivery_state,NULL,false,'{"accepted":true}'::jsonb
  );
  IF attempt_id IS NULL THEN RAISE EXCEPTION 'Provider result was not recorded'; END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='44444444-4444-4444-8444-444444444444';
  IF req.status <> 'ACCEPTED' THEN RAISE EXCEPTION 'Accepted result not finalized'; END IF;
END
$assert$;

-- Pre-provider failures may be recorded while the request is still PENDING,
-- but only when the Edge Function explicitly labels the failure pre_provider.
UPDATE henvalt.recovery_interventions
   SET status='SENDING'
 WHERE id='22222222-2222-4222-8222-222222222222';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 '22222222-2222-4222-8222-222222222222',
 '11111111-1111-4111-8111-111111111111',
 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
 'EMAIL','buyer@example.test','idempotency-pre-provider-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '33333333-3333-4333-8333-333333333333',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
);
DO $assert$
DECLARE r uuid;
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
    '22222222-2222-4222-8222-222222222222',
    '11111111-1111-4111-8111-111111111111',
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    'buyer@example.test','idempotency-pre-provider-1'
  );
  r := henvalt.record_delivery_result(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
    'mailersend',NULL,0,'FAILED'::henvalt.delivery_state,
    'PRE_PROVIDER_CREDENTIAL_FAILURE',true,
    '{"henvalt_delivery_stage":"pre_provider","reason":"credential_unavailable"}'::jsonb
  );
  IF r IS NULL OR (SELECT status FROM henvalt.delivery_requests WHERE id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1') <> 'FAILED' THEN
    RAISE EXCEPTION 'Pre-provider failure did not record safely';
  END IF;
END
$assert$;

-- A forged provider acceptance without the egress marker must be rejected.
UPDATE henvalt.recovery_interventions
   SET status='SENDING'
 WHERE id='22222222-2222-4222-8222-222222222222';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 '22222222-2222-4222-8222-222222222222',
 '11111111-1111-4111-8111-111111111111',
 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
 'EMAIL','buyer@example.test','idempotency-forged-accept-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '33333333-3333-4333-8333-333333333333',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
);
DO $assert$
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
    '22222222-2222-4222-8222-222222222222',
    '11111111-1111-4111-8111-111111111111',
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    'buyer@example.test','idempotency-forged-accept-1'
  );
  BEGIN
    PERFORM henvalt.record_delivery_result(
      'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
      'mailersend','forged-provider-message',202,
      'ACCEPTED'::henvalt.delivery_state,NULL,false,'{"accepted":true}'::jsonb
    );
    RAISE EXCEPTION 'Forged pre-egress acceptance unexpectedly recorded';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
END
$assert$;

-- A profile version change between authorization and egress invalidates the
-- stored snapshot and blocks the final provider-egress permit.
UPDATE henvalt.recovery_interventions
   SET status='SENDING'
 WHERE id='22222222-2222-4222-8222-222222222222';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 '22222222-2222-4222-8222-222222222222',
 '11111111-1111-4111-8111-111111111111',
 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
 'EMAIL','buyer@example.test','idempotency-stale-profile-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '33333333-3333-4333-8333-333333333333',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
);
DO $assert$
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3',
    '22222222-2222-4222-8222-222222222222',
    '11111111-1111-4111-8111-111111111111',
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    'buyer@example.test','idempotency-stale-profile-1'
  );
  PERFORM henvalt.get_mailersend_token_for_delivery_legacy_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3'
  );
  UPDATE henvalt.shopify_sender_profiles
     SET profile=jsonb_set(profile,'{legal_business_name}','"Changed Store Name"')
   WHERE id='77777777-7777-4777-8777-777777777777';
  BEGIN
    PERFORM henvalt.mark_mailersend_provider_egress_started(
      'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3'
    );
    RAISE EXCEPTION 'Stale sender profile unexpectedly passed egress';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
END
$assert$;

SELECT 'connection-scoped sender snapshot, pre-egress state and egress fence passed' AS result;
