\set ON_ERROR_STOP on
UPDATE henvalt.recovery_interventions
   SET status='SENDING', sent_at=NULL, delivered_at=NULL, updated_at=clock_timestamp()
 WHERE id='99999999-9999-4999-8999-999999999999';

INSERT INTO henvalt.delivery_requests(
  id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
  recipient_reference,idempotency_key,status,provider,delivery_mode,
  message_reference,shopify_connection_id
) VALUES (
  '80808080-8080-4080-8080-808080808080',
  '11111111-1111-4111-8111-111111111111',
  '99999999-9999-4999-8999-999999999999',
  'ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  'EMAIL','buyer@example.test','two-session-result-reaper-race','PENDING',
  'mailersend','HENVALT_MANAGED',
  '13131313-1313-4313-8313-131313131313',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);

DO $setup$
DECLARE
  v_auth jsonb;
  v_claim jsonb;
BEGIN
  v_auth := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '80808080-8080-4080-8080-808080808080',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'two-session-result-reaper-race'
  );
  IF COALESCE((v_auth->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Two-session race authorization failed: %',v_auth;
  END IF;

  v_claim := henvalt.claim_mailersend_delivery_v2(
    '11111111-1111-4111-8111-111111111111',
    '80808080-8080-4080-8080-808080808080',
    'two-session-race-worker',
    120
  );
  IF v_claim->>'attempt_id' IS NULL THEN
    RAISE EXCEPTION 'Two-session race claim did not produce attempt: %',v_claim;
  END IF;
END
$setup$;

UPDATE henvalt.delivery_requests
   SET provider_claim_expires_at=clock_timestamp()-interval '1 second'
 WHERE id='80808080-8080-4080-8080-808080808080';
