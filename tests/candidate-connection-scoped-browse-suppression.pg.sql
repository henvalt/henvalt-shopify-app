\set ON_ERROR_STOP on
\i tests/candidate-exact-connection-delivery-authorization-bootstrap.sql
\i supabase/migrations/20261204150000_authorize_delivery_on_exact_shopify_connection.sql
\i supabase/migrations/20261204170000_connection_scoped_browse_suppression.sql

-- Source event belongs to store A.
INSERT INTO henvalt.canonical_events
(id,tenant_id,shopify_connection_id,source,event_type,session_reference,occurred_at)
VALUES
('20202020-2020-4020-8020-202020202020','11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','SHOPIFY_WEB_PIXEL','PRODUCT_VIEWED','session-a',now()-interval '10 minutes');

-- Store B activity with the same session token must not suppress store A.
INSERT INTO henvalt.canonical_events
(id,tenant_id,shopify_connection_id,source,event_type,session_reference,occurred_at)
VALUES
('21212121-2121-4121-8121-212121212121','11111111-1111-4111-8111-111111111111',
 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','SHOPIFY_WEB_PIXEL','CHECKOUT_STARTED','session-a',now());
DO $$
BEGIN
 IF henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-a',
   '20202020-2020-4020-8020-202020202020',NULL
 ) THEN RAISE EXCEPTION 'Sibling-store pixel activity incorrectly suppressed store A'; END IF;
END $$;

-- Same-store activity must suppress.
DELETE FROM henvalt.canonical_events WHERE id='21212121-2121-4121-8121-212121212121';
INSERT INTO henvalt.canonical_events
(id,tenant_id,shopify_connection_id,source,event_type,session_reference,occurred_at)
VALUES
('22222222-2222-4222-8222-222222222222','11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','SHOPIFY_WEB_PIXEL','PRODUCT_ADDED_TO_CART','session-a',now());
DO $$
BEGIN
 IF NOT henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-a',
   '20202020-2020-4020-8020-202020202020',NULL
 ) THEN RAISE EXCEPTION 'Same-store pixel activity did not suppress recovery'; END IF;
END $$;

-- Unscoped later events fail closed instead of being attributed to either store.
DELETE FROM henvalt.canonical_events WHERE id='22222222-2222-4222-8222-222222222222';
INSERT INTO henvalt.canonical_events
(id,tenant_id,shopify_connection_id,source,event_type,session_reference,occurred_at)
VALUES
('23232323-2323-4323-8323-232323232323','11111111-1111-4111-8111-111111111111',
 NULL,'SHOPIFY_WEB_PIXEL','CHECKOUT_STARTED','session-a',now());
DO $$
BEGIN
 IF NOT henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-a',
   '20202020-2020-4020-8020-202020202020',NULL
 ) THEN RAISE EXCEPTION 'Unscoped event did not fail closed'; END IF;
END $$;

-- Source events for the alias cases are themselves scoped to store A.
INSERT INTO henvalt.canonical_events
(id,tenant_id,shopify_connection_id,source,event_type,session_reference,occurred_at)
VALUES
('27272727-2727-4727-8727-272727272727','11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','SHOPIFY_WEB_PIXEL','PRODUCT_VIEWED','session-b',now()-interval '10 minutes'),
('28282828-2828-4828-8828-282828282828','11111111-1111-4111-8111-111111111111',
 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','SHOPIFY_WEB_PIXEL','PRODUCT_VIEWED','session-unscoped',now()-interval '10 minutes');

DELETE FROM henvalt.canonical_events WHERE id='23232323-2323-4323-8323-232323232323';

DELETE FROM henvalt.canonical_events WHERE id='23232323-2323-4323-8323-232323232323';

DELETE FROM henvalt.canonical_events WHERE id='23232323-2323-4323-8323-232323232323';

-- Session aliases resolve only through a session owned by the same connection.
INSERT INTO henvalt.sessions(id,tenant_id,session_reference,shopify_connection_id) VALUES
 ('24242424-2424-4424-8424-242424242424','11111111-1111-4111-8111-111111111111','session-b','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'),
 ('25252525-2525-4525-8525-252525252525','11111111-1111-4111-8111-111111111111','session-a','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'),
 ('26262626-2626-4626-8626-262626262626','11111111-1111-4111-8111-111111111111','session-unscoped',NULL);
INSERT INTO henvalt.session_aliases(tenant_id,alias_reference,session_reference) VALUES
 ('11111111-1111-4111-8111-111111111111','cart-b','session-b'),
 ('11111111-1111-4111-8111-111111111111','cart-a','session-a'),
 ('11111111-1111-4111-8111-111111111111','cart-unscoped','session-unscoped');
UPDATE henvalt.checkouts SET session_reference=NULL,metadata='{"cart_token":"cart-b"}'
 WHERE id='dddddddd-dddd-4ddd-8ddd-dddddddddddd';
DO $$
BEGIN
 IF henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-b',
   '27272727-2727-4727-8727-272727272727',NULL
 ) THEN RAISE EXCEPTION 'Sibling-store session alias incorrectly suppressed store A'; END IF;
END $$;

-- Same-store alias must suppress.
UPDATE henvalt.checkouts SET metadata='{"cart_token":"cart-a"}'
 WHERE id='dddddddd-dddd-4ddd-8ddd-dddddddddddd';
DO $$
BEGIN
 IF NOT henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-a',
   '20202020-2020-4020-8020-202020202020',NULL
 ) THEN RAISE EXCEPTION 'Same-store session alias did not suppress recovery'; END IF;
END $$;

-- A source event missing from the exact connection fails closed.
DO $$
BEGIN
 IF NOT henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-a',
   '21212121-2121-4121-8121-212121212121',NULL
 ) THEN RAISE EXCEPTION 'Mismatched source event did not fail closed'; END IF;
END $$;

-- An unscoped alias is ambiguous and must fail closed.
UPDATE henvalt.checkouts SET metadata='{"cart_token":"cart-unscoped"}'
 WHERE id='dddddddd-dddd-4ddd-8ddd-dddddddddddd';
DO $$
BEGIN
 IF NOT henvalt.browse_opportunity_advanced(
   '11111111-1111-4111-8111-111111111111',
   'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','session-unscoped',
   '28282828-2828-4828-8828-282828282828',NULL
 ) THEN RAISE EXCEPTION 'Unscoped session alias did not fail closed'; END IF;
END $$;

\echo 'PASS: connection-scoped browse suppression PostgreSQL 17 fixture (synthetic only)'
