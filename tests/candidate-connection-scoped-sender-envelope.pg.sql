\set ON_ERROR_STOP on
\i tests/candidate-connection-scoped-sender-envelope-bootstrap.sql
\i supabase/migrations/20261205160000_connection_scoped_sender_envelope.sql

INSERT INTO henvalt.tenants(id,status) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','ACTIVE');
INSERT INTO henvalt.shopify_connections(id,tenant_id,shop_domain,active) VALUES
 ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','store-a.myshopify.com',true),
 ('cccccccc-cccc-4ccc-8ccc-cccccccccccc','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','store-b.myshopify.com',true);

INSERT INTO henvalt.provider_configs(
 id,tenant_id,channel,provider,active,credentials_secret_ref,configuration
) VALUES (
 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','EMAIL','mailersend',true,
 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
 '{"credential_validated":true,"verified_domain":"example.test"}'
);

INSERT INTO henvalt.shopify_sender_profiles(
 id,tenant_id,shopify_connection_id,profile,complete,postal_address_present,confirmed_at
) VALUES
 ('22222222-2222-4222-8222-222222222222','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  '{"legal_business_name":"Store A Ltd","address_line_1":"1 Alpha Road","city":"London","country_code":"GB","contact_email":"a@example.test"}',true,true,now()),
 ('33333333-3333-4333-8333-333333333333','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  '{"legal_business_name":"Store B LLC","address_line_1":"2 Beta Street","city":"New York","country_code":"US","contact_email":"b@example.test"}',true,true,now());

INSERT INTO henvalt.sending_identities(
 id,tenant_id,shopify_connection_id,channel,delivery_mode,provider,sender_reference,
 provider_config_id,active,metadata
) VALUES
 ('44444444-4444-4444-8444-444444444444','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  'EMAIL','HENVALT_MANAGED','mailersend','recover-a@example.test','dddddddd-dddd-4ddd-8ddd-dddddddddddd',true,'{"reply_to":"a-reply@example.test"}'),
 ('55555555-5555-4555-8555-555555555555','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  'EMAIL','HENVALT_MANAGED','mailersend','recover-b@example.test','dddddddd-dddd-4ddd-8ddd-dddddddddddd',true,'{"reply_to":"b-reply@example.test"}'),
 -- Legacy tenant-wide identity is deliberately left active; exact resolution
 -- must never fall back to it.
 ('66666666-6666-4666-8666-666666666666','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',NULL,
  'EMAIL','HENVALT_MANAGED','mailersend','legacy@example.test','dddddddd-dddd-4ddd-8ddd-dddddddddddd',true,'{}');

INSERT INTO henvalt.opportunities(id,tenant_id,shopify_connection_id,status,metadata) VALUES
 ('77777777-7777-4777-8777-777777777777','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','ELIGIBLE','{"shop_domain":"store-a.myshopify.com"}'),
 ('88888888-8888-4888-8888-888888888888','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc','ELIGIBLE','{"shop_domain":"store-b.myshopify.com"}');
INSERT INTO henvalt.recovery_sequences(id,tenant_id,shopify_connection_id,opportunity_id,status) VALUES
 ('99999999-9999-4999-8999-999999999999','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','77777777-7777-4777-8777-777777777777','ACTIVE'),
 ('12121212-1212-4212-8212-121212121212','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc','88888888-8888-4888-8888-888888888888','ACTIVE');
INSERT INTO henvalt.recovery_interventions(id,tenant_id,shopify_connection_id,opportunity_id,sequence_id,status) VALUES
 ('13131313-1313-4313-8313-131313131313','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','77777777-7777-4777-8777-777777777777','99999999-9999-4999-8999-999999999999','SENDING'),
 ('14141414-1414-4414-8414-141414141414','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc','88888888-8888-4888-8888-888888888888','12121212-1212-4212-8212-121212121212','SENDING');
INSERT INTO henvalt.messages(id,tenant_id,intervention_id,recipient,subject,body) VALUES
 ('15151515-1515-4515-8515-151515151515','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','13131313-1313-4313-8313-131313131313','buyer-a@example.test','A subject','<html><body>Store A recovery</body></html>'),
 ('16161616-1616-4616-8616-161616161616','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','14141414-1414-4414-8414-141414141414','buyer-b@example.test','B subject','<html><body>Store B recovery</body></html>');
INSERT INTO henvalt.delivery_requests(
 id,tenant_id,shopify_connection_id,intervention_id,opportunity_id,recovery_id,message_reference,
 recipient_reference,channel,delivery_mode,provider,status
) VALUES
 ('17171717-1717-4717-8717-171717171717','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  '13131313-1313-4313-8313-131313131313','77777777-7777-4777-8777-777777777777','99999999-9999-4999-8999-999999999999',
  '15151515-1515-4515-8515-151515151515','buyer-a@example.test','EMAIL','HENVALT_MANAGED','mailersend','PENDING'),
 ('18181818-1818-4818-8818-181818181818','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  '14141414-1414-4414-8414-141414141414','88888888-8888-4888-8888-888888888888','12121212-1212-4212-8212-121212121212',
  '16161616-1616-4616-8616-161616161616','buyer-b@example.test','EMAIL','HENVALT_MANAGED','mailersend','PENDING');

DO $assert$
DECLARE a jsonb; b jsonb;
BEGIN
  a := henvalt.build_mailersend_delivery_envelope(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','17171717-1717-4717-8717-171717171717'
  );
  b := henvalt.build_mailersend_delivery_envelope(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','18181818-1818-4818-8818-181818181818'
  );

  IF a IS NULL OR b IS NULL THEN RAISE EXCEPTION 'Expected both exact sender envelopes'; END IF;
  IF a->>'from_email' <> 'recover-a@example.test'
     OR a->>'from_name' <> 'Store A Ltd'
     OR a->>'sender_identity_id' <> '44444444-4444-4444-8444-444444444444'
     OR a->>'sender_profile_id' <> '22222222-2222-4222-8222-222222222222'
     OR a->>'provider_config_id' <> 'dddddddd-dddd-4ddd-8ddd-dddddddddddd' THEN
    RAISE EXCEPTION 'Store A sender envelope crossed or fell back: %', a;
  END IF;
  IF b->>'from_email' <> 'recover-b@example.test'
     OR b->>'from_name' <> 'Store B LLC'
     OR b->>'sender_identity_id' <> '55555555-5555-4555-8555-555555555555'
     OR b->>'sender_profile_id' <> '33333333-3333-4333-8333-333333333333'
     OR b->>'provider_config_id' <> 'dddddddd-dddd-4ddd-8ddd-dddddddddddd' THEN
    RAISE EXCEPTION 'Store B sender envelope crossed or shared provider was rejected: %', b;
  END IF;
  IF a->>'provider_config_id' <> b->>'provider_config_id' THEN
    RAISE EXCEPTION 'A shared tenant provider config was not reusable';
  END IF;
END
$assert$;

-- Profile changes increment a version so a later egress fence can detect stale
-- authorization snapshots.
UPDATE henvalt.shopify_sender_profiles
   SET profile=jsonb_set(profile,'{legal_business_name}','"Store A Updated Ltd"')
 WHERE shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
DO $assert$
DECLARE a jsonb;
BEGIN
  a := henvalt.build_mailersend_delivery_envelope(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','17171717-1717-4717-8717-171717171717'
  );
  IF a->>'sender_profile_version' <> '2'
     OR a->>'from_name' <> 'Store A Updated Ltd' THEN
    RAISE EXCEPTION 'Profile version did not advance with profile content';
  END IF;
END
$assert$;

-- Composite foreign keys prevent a Store B identity from being attached to
-- Store A's delivery request.
DO $assert$
BEGIN
  BEGIN
    UPDATE henvalt.delivery_requests
       SET sender_identity_id='55555555-5555-4555-8555-555555555555',
           sender_profile_id='22222222-2222-4222-8222-222222222222',
           sender_profile_version=2,
           sender_envelope_sha256=repeat('a',64),
           status='UNKNOWN'
     WHERE id='17171717-1717-4717-8717-171717171717';
    RAISE EXCEPTION 'Cross-connection identity unexpectedly attached';
  EXCEPTION WHEN foreign_key_violation THEN
    NULL;
  END;
END
$assert$;

-- A valid snapshot is accepted once and cannot be rewritten afterward.
UPDATE henvalt.delivery_requests
   SET sender_identity_id='44444444-4444-4444-8444-444444444444',
       sender_profile_id='22222222-2222-4222-8222-222222222222',
       sender_profile_version=2,
       sender_envelope_sha256=repeat('b',64),
       status='UNKNOWN'
 WHERE id='17171717-1717-4717-8717-171717171717';

DO $assert$
BEGIN
  BEGIN
    UPDATE henvalt.delivery_requests
       SET sender_profile_version=1
     WHERE id='17171717-1717-4717-8717-171717171717';
    RAISE EXCEPTION 'Immutable sender snapshot unexpectedly changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Immutable sender snapshot unexpectedly changed' THEN RAISE; END IF;
    IF SQLERRM<>'DELIVERY_SENDER_ENVELOPE_IMMUTABLE' THEN RAISE; END IF;
  END;
END
$assert$;

-- A second active identity for one connection/channel is rejected.
DO $assert$
BEGIN
  BEGIN
    INSERT INTO henvalt.sending_identities(
      id,tenant_id,shopify_connection_id,channel,delivery_mode,provider,
      sender_reference,provider_config_id,active,metadata
    ) VALUES (
      '19191919-1919-4919-8919-191919191919',
      'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
      'EMAIL','HENVALT_MANAGED','mailersend','other-a@example.test',
      'dddddddd-dddd-4ddd-8ddd-dddddddddddd',true,'{}'
    );
    RAISE EXCEPTION 'Duplicate active connection sender identity unexpectedly inserted';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;
END
$assert$;

SELECT 'connection-scoped sender envelope acceptance passed' AS result;
