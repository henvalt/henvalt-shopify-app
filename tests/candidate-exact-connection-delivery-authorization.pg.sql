\set ON_ERROR_STOP on
\i tests/candidate-exact-connection-delivery-authorization-bootstrap.sql
\i supabase/migrations/20261204150000_authorize_delivery_on_exact_shopify_connection.sql

CREATE OR REPLACE FUNCTION henvalt.assert_denied(p_reason text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
 r := henvalt.authorize_delivery_request(
  '11111111-1111-4111-8111-111111111111','16161616-1616-4616-8616-161616161616',
  '99999999-9999-4999-8999-999999999999','ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','buyer@example.test','idempotency-a');
 IF coalesce((r->>'can_send')::boolean,false) IS TRUE OR r->>'reason' IS DISTINCT FROM p_reason THEN
  RAISE EXCEPTION 'Expected deny %, received %',p_reason,r;
 END IF;
END $$;

-- Each same-tenant sibling-store mismatch must fail closed.
UPDATE henvalt.delivery_requests SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('INTERVENTION_CONNECTION_OR_OPPORTUNITY_MISMATCH');
UPDATE henvalt.delivery_requests SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

UPDATE henvalt.recovery_interventions SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('INTERVENTION_CONNECTION_OR_OPPORTUNITY_MISMATCH');
UPDATE henvalt.recovery_interventions SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

UPDATE henvalt.recovery_sequences SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('RECOVERY_CONNECTION_OR_OPPORTUNITY_MISMATCH');
UPDATE henvalt.recovery_sequences SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

UPDATE henvalt.opportunities SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('OPPORTUNITY_CONNECTION_MISMATCH');
UPDATE henvalt.opportunities SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

UPDATE henvalt.customers SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('EMAIL_CONSENT_OR_RECIPIENT_INVALID');
UPDATE henvalt.customers SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

UPDATE henvalt.checkouts SET shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
SELECT henvalt.assert_denied('SHOPIFY_CONNECTION_INACTIVE_OR_MISSING');
UPDATE henvalt.checkouts SET shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

-- Both records belong to store A, but the opportunity points at customer B
-- while its checkout belongs to customer A. This must not authorize a send.
UPDATE henvalt.opportunities
 SET customer_id='22222222-2222-4222-8222-222222222222';
SELECT henvalt.assert_denied('CHECKOUT_CUSTOMER_MISMATCH');
UPDATE henvalt.opportunities
 SET customer_id='cccccccc-cccc-4ccc-8ccc-cccccccccccc';

-- Exercise customer-level suppression on browse recovery, where a same-tenant
-- customer can legitimately appear in more than one Shopify connection.
UPDATE henvalt.opportunities
 SET opportunity_type='BROWSE_ABANDONMENT', checkout_id=NULL,
     metadata='{"shop_domain":"shop-a.myshopify.com"}';
UPDATE henvalt.tenants
 SET settings='{"henvalt_app":{"recoveryEnabled":true,"recovery":{"flows":[{"eventType":"abandoned_checkout","enabled":true},{"eventType":"browse_abandonment","enabled":true}]}}}';

-- An unscoped matching paid order must stop the browse recovery for review.
INSERT INTO henvalt.orders(id,tenant_id,customer_id,checkout_id,shopify_connection_id,ordered_at,financial_status)
VALUES ('17171717-1717-4717-8717-171717171717','11111111-1111-4111-8111-111111111111',
 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',NULL,NULL,now(),'paid');
SELECT henvalt.assert_denied('UNSCOPED_ORDER_REQUIRES_REVIEW');
DELETE FROM henvalt.orders;

-- A paid order in the sibling store for the same customer must not suppress
-- this store's browse recovery.
INSERT INTO henvalt.orders(id,tenant_id,customer_id,checkout_id,shopify_connection_id,ordered_at,financial_status)
VALUES ('18181818-1818-4818-8818-181818181818','11111111-1111-4111-8111-111111111111',
 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',NULL,
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',now(),'paid');
UPDATE henvalt.delivery_requests SET status='PENDING';
DO $$
DECLARE r jsonb;
BEGIN
 r := henvalt.authorize_delivery_request(
  '11111111-1111-4111-8111-111111111111','16161616-1616-4616-8616-161616161616',
  '99999999-9999-4999-8999-999999999999','ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','buyer@example.test','idempotency-a');
 IF coalesce((r->>'can_send')::boolean,false) IS NOT TRUE THEN
  RAISE EXCEPTION 'Sibling-store order incorrectly suppressed valid store A request: %',r;
 END IF;
END $$;

-- A matching paid order in the authorized store must suppress the request.
DELETE FROM henvalt.orders;
UPDATE henvalt.delivery_requests SET status='PENDING';
INSERT INTO henvalt.orders(id,tenant_id,customer_id,checkout_id,shopify_connection_id,ordered_at,financial_status)
VALUES ('19191919-1919-4919-8919-191919191919','11111111-1111-4111-8111-111111111111',
 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',NULL,
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',now(),'paid');
SELECT henvalt.assert_denied('CUSTOMER_ALREADY_CONVERTED');

\echo 'PASS: PR #42 exact-connection PostgreSQL behavioral acceptance (isolated fixture only)'
