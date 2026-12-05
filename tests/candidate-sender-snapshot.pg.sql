\set ON_ERROR_STOP on
\i tests/candidate-sender-snapshot-bootstrap.sql
\i supabase/migrations/20261204150000_authorize_delivery_on_exact_shopify_connection.sql
\i supabase/migrations/20261205160000_connection_scoped_sender_envelope.sql
\i supabase/migrations/20261205170000_bind_connection_scoped_sender_snapshot.sql

-- Give the tenant one verified provider account and two connection-specific
-- sender identities. The old tenant-wide identity remains active as a decoy.
UPDATE henvalt.provider_configs
   SET credentials_secret_ref='19191919-1919-4919-8919-191919191919',
       configuration='{"credential_validated":true,"verified_domain":"example.test"}'::jsonb,
       active=true, updated_at=now()
 WHERE id='14141414-1414-4414-8414-141414141414';
INSERT INTO vault.decrypted_secrets(id,name,decrypted_secret) VALUES
 ('19191919-1919-4919-8919-191919191919','henvalt_mailersend_provider_token','synthetic-mailersend-token'),
 ('29292929-2929-4929-8929-292929292929','henvalt_reply_routing_token_secret','synthetic-reply-routing-secret-with-at-least-32-characters'),
 ('29292928-2929-4929-8929-292929292928','henvalt_mailersend_inbound_route_secret','synthetic-inbound-route-secret-with-at-least-32-characters');

UPDATE henvalt.tenants
   SET settings = settings || '{"reply_handling_enabled":true}'::jsonb
 WHERE id='11111111-1111-4111-8111-111111111111';

INSERT INTO henvalt.shopify_sender_profiles(
 id,tenant_id,shopify_connection_id,profile,complete,postal_address_present,confirmed_at
) VALUES (
 '17171717-1717-4717-8717-171717171717',
 '11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 '{"legal_business_name":"Store A Ltd","address_line_1":"1 Alpha Road","city":"London","country_code":"GB","contact_email":"reply@example.test"}',
 true,true,now()
);

INSERT INTO henvalt.sending_identities(
 id,tenant_id,shopify_connection_id,channel,active,sender_reference,
 provider_config_id,provider,delivery_mode,metadata,created_at,updated_at
) VALUES (
 '18181818-1818-4818-8818-181818181818',
 '11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
 'EMAIL',true,'sender@example.test',
 '14141414-1414-4414-8414-141414141414','mailersend','HENVALT_MANAGED',
 '{"reply_to":"reply@example.test","from_name":"ignored-tenant-name"}',now(),now()
);

UPDATE henvalt.messages
   SET body='<html><body>Recovery message. <a href="https://henvalt.com/unsubscribe/test">Unsubscribe</a></body></html>',
       metadata=jsonb_build_object('unsubscribe_url','https://henvalt.com/unsubscribe/test')
 WHERE id='13131313-1313-4313-8313-131313131313';

DO $assert$
DECLARE
  auth_result jsonb;
  token_value text;
  assertion_ok boolean;
  reply_to_value text;
  attempt_id uuid;
  req henvalt.delivery_requests%ROWTYPE;
BEGIN
  auth_result := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '16161616-1616-4616-8616-161616161616',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'idempotency-a'
  );

  IF COALESCE((auth_result->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Authorization failed: %',auth_result;
  END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='16161616-1616-4616-8616-161616161616';
  IF req.status <> 'PENDING'
     OR req.provider_claimed_at IS NOT NULL
     OR req.provider_egress_started_at IS NOT NULL
     OR req.sender_identity_id <> '18181818-1818-4818-8818-181818181818'
     OR req.sender_profile_id <> '17171717-1717-4717-8717-171717171717'
     OR req.sender_profile_version <> 1
     OR req.sender_envelope_sha256 IS NULL THEN
    RAISE EXCEPTION 'Authorization did not persist a PENDING immutable sender snapshot: %',row_to_json(req);
  END IF;

  RAISE NOTICE 'pre-token debug: request=%, lineage=%, flow=%, checkout=%, no_order=%, no_suppression=%',
    (SELECT status::text || '/' || channel || '/' || provider || '/' || COALESCE(provider_claimed_at::text,'null') || '/' || COALESCE(provider_egress_started_at::text,'null') FROM henvalt.delivery_requests WHERE id='16161616-1616-4616-8616-161616161616'),
    EXISTS (
      SELECT 1 FROM henvalt.opportunities o
      JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id AND c.shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
      JOIN henvalt.recovery_interventions ri ON ri.id='99999999-9999-4999-8999-999999999999' AND ri.tenant_id=o.tenant_id AND ri.shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' AND ri.opportunity_id=o.id
      JOIN henvalt.recovery_sequences rs ON rs.id='ffffffff-ffff-4fff-8fff-ffffffffffff' AND rs.tenant_id=o.tenant_id AND rs.shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' AND rs.opportunity_id=o.id
      JOIN henvalt.tenants t ON t.id=o.tenant_id AND t.status='ACTIVE'
      JOIN henvalt.shopify_connections sc ON sc.id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' AND sc.tenant_id=o.tenant_id AND sc.active IS TRUE
      WHERE o.id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee' AND o.status='ELIGIBLE'
        AND lower(c.email)='buyer@example.test' AND ri.status='SENDING' AND rs.status='ACTIVE'
    ),
    EXISTS (
      SELECT 1 FROM henvalt.tenants t
      WHERE t.id='11111111-1111-4111-8111-111111111111'
        AND COALESCE((t.settings #>> '{henvalt_app,recoveryEnabled}')::boolean,false)
        AND EXISTS (
          SELECT 1 FROM jsonb_array_elements(t.settings #> '{henvalt_app,recovery,flows}') flow
          WHERE flow->>'eventType'='abandoned_checkout' AND COALESCE((flow->>'enabled')::boolean,false)
        )
    ),
    EXISTS (
      SELECT 1 FROM henvalt.checkouts ck JOIN henvalt.shopify_connections sc
       ON sc.id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' AND sc.tenant_id=ck.tenant_id
      WHERE ck.id='dddddddd-dddd-4ddd-8ddd-dddddddddddd'
        AND lower(sc.shop_domain)=lower(ck.metadata->>'shop_domain') AND sc.active IS TRUE
    ),
    NOT EXISTS (SELECT 1 FROM henvalt.orders WHERE tenant_id='11111111-1111-4111-8111-111111111111' AND checkout_id='dddddddd-dddd-4ddd-8ddd-dddddddddddd'),
    NOT EXISTS (SELECT 1 FROM henvalt.email_suppressions WHERE tenant_id='11111111-1111-4111-8111-111111111111' AND active IS TRUE);
  
  token_value := henvalt.get_mailersend_token_for_delivery_legacy_v1(
    '11111111-1111-4111-8111-111111111111',
    '16161616-1616-4616-8616-161616161616'
  );
  IF token_value <> 'synthetic-mailersend-token' THEN
    RAISE EXCEPTION 'Unexpected provider token result';
  END IF;

  reply_to_value := henvalt.get_mailersend_reply_to_for_delivery(
    '11111111-1111-4111-8111-111111111111',
    '16161616-1616-4616-8616-161616161616'
  );
  IF reply_to_value NOT LIKE 'reply+%@inbound.henvalt.com' THEN
    RAISE EXCEPTION 'Reply routing token was not generated: %',reply_to_value;
  END IF;

  assertion_ok := henvalt.assert_mailersend_delivery_envelope(
    '11111111-1111-4111-8111-111111111111',
    '16161616-1616-4616-8616-161616161616',
    auth_result->>'to',
    auth_result->>'from_email',
    auth_result->>'from_name',
    reply_to_value,
    auth_result->>'subject',
    auth_result->>'html_body',
    auth_result->>'text_body'
  );
  IF assertion_ok IS NOT TRUE THEN
    RAISE EXCEPTION 'Exact sender envelope assertion failed: %',auth_result;
  END IF;

  IF henvalt.mark_mailersend_provider_egress_started(
    '11111111-1111-4111-8111-111111111111',
    '16161616-1616-4616-8616-161616161616'
  ) IS NOT TRUE THEN
    RAISE EXCEPTION 'Egress permit not granted';
  END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='16161616-1616-4616-8616-161616161616';
  IF req.status <> 'UNKNOWN' OR req.provider_egress_started_at IS NULL THEN
    RAISE EXCEPTION 'UNKNOWN was not coupled to the durable egress marker';
  END IF;

  attempt_id := henvalt.record_delivery_result(
    '16161616-1616-4616-8616-161616161616',
    'mailersend','synthetic-provider-message-1',202,
    'ACCEPTED'::henvalt.delivery_state,NULL,false,'{"accepted":true}'::jsonb
  );
  IF attempt_id IS NULL THEN RAISE EXCEPTION 'Provider result was not recorded'; END IF;
  SELECT * INTO req FROM henvalt.delivery_requests
   WHERE id='16161616-1616-4616-8616-161616161616';
  IF req.status <> 'ACCEPTED' THEN RAISE EXCEPTION 'Accepted result not finalized'; END IF;
END
$assert$;

-- Pre-provider failures may be recorded while the request is still PENDING,
-- but only when the Edge Function explicitly labels the failure pre_provider.
UPDATE henvalt.recovery_interventions
   SET status='SENDING'
 WHERE id='99999999-9999-4999-8999-999999999999';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 '20202020-2020-4020-8020-202020202020',
 '11111111-1111-4111-8111-111111111111',
 '99999999-9999-4999-8999-999999999999',
 'ffffffff-ffff-4fff-8fff-ffffffffffff',
 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
 'EMAIL','buyer@example.test','idempotency-pre-provider-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '13131313-1313-4313-8313-131313131313',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);
DO $assert$
DECLARE r uuid;
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '20202020-2020-4020-8020-202020202020',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test','idempotency-pre-provider-1'
  );
  r := henvalt.record_delivery_result(
    '20202020-2020-4020-8020-202020202020',
    'mailersend',NULL,0,'FAILED'::henvalt.delivery_state,
    'PRE_PROVIDER_CREDENTIAL_FAILURE',true,
    '{"henvalt_delivery_stage":"pre_provider","reason":"credential_unavailable"}'::jsonb
  );
  IF r IS NULL OR (SELECT status FROM henvalt.delivery_requests WHERE id='20202020-2020-4020-8020-202020202020') <> 'FAILED' THEN
    RAISE EXCEPTION 'Pre-provider failure did not record safely';
  END IF;
END
$assert$;

-- A forged provider acceptance without the egress marker must be rejected.
UPDATE henvalt.recovery_interventions
   SET status='SENDING'
 WHERE id='99999999-9999-4999-8999-999999999999';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 '30303030-3030-4030-8030-303030303030',
 '11111111-1111-4111-8111-111111111111',
 '99999999-9999-4999-8999-999999999999',
 'ffffffff-ffff-4fff-8fff-ffffffffffff',
 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
 'EMAIL','buyer@example.test','idempotency-forged-accept-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '13131313-1313-4313-8313-131313131313',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);
DO $assert$
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '30303030-3030-4030-8030-303030303030',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test','idempotency-forged-accept-1'
  );
  BEGIN
    PERFORM henvalt.record_delivery_result(
      '30303030-3030-4030-8030-303030303030',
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
 WHERE id='99999999-9999-4999-8999-999999999999';
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
 recipient_reference,idempotency_key,status,provider,delivery_mode,
 message_reference,shopify_connection_id
) VALUES (
 '40404040-4040-4040-8040-404040404040',
 '11111111-1111-4111-8111-111111111111',
 '99999999-9999-4999-8999-999999999999',
 'ffffffff-ffff-4fff-8fff-ffffffffffff',
 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
 'EMAIL','buyer@example.test','idempotency-stale-profile-1','PENDING',
 'mailersend','HENVALT_MANAGED',
 '13131313-1313-4313-8313-131313131313',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);
DO $assert$
BEGIN
  PERFORM henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '40404040-4040-4040-8040-404040404040',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test','idempotency-stale-profile-1'
  );
  PERFORM henvalt.get_mailersend_token_for_delivery_legacy_v1(
    '11111111-1111-4111-8111-111111111111',
    '40404040-4040-4040-8040-404040404040'
  );
  UPDATE henvalt.shopify_sender_profiles
     SET profile=jsonb_set(profile,'{legal_business_name}','"Changed Store Name"')
   WHERE id='17171717-1717-4717-8717-171717171717';
  BEGIN
    PERFORM henvalt.mark_mailersend_provider_egress_started(
      '11111111-1111-4111-8111-111111111111',
      '40404040-4040-4040-8040-404040404040'
    );
    RAISE EXCEPTION 'Stale sender profile unexpectedly passed egress';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
END
$assert$;

SELECT 'connection-scoped sender snapshot, pre-egress state and egress fence passed' AS result;
