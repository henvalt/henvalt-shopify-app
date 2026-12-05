\set ON_ERROR_STOP on
\i tests/candidate-connection-scoped-sender-profiles-bootstrap.sql
\i supabase/migrations/20261204180000_connection_scoped_sender_profiles.sql

INSERT INTO henvalt.tenants(id,name,status) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Shared tenant','ACTIVE');
INSERT INTO henvalt.shopify_connections(id,tenant_id,shop_domain,active) VALUES
 ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','store-a.myshopify.com',true),
 ('cccccccc-cccc-4ccc-8ccc-cccccccccccc','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','store-b.myshopify.com',true);
INSERT INTO henvalt.recovery_interventions(id,tenant_id,shopify_connection_id) VALUES
 ('dddddddd-dddd-4ddd-8ddd-dddddddddddd','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'),
 ('eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc');
INSERT INTO henvalt.shopify_sender_profiles(tenant_id,shopify_connection_id,profile,complete,postal_address_present,confirmed_at) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  '{"legal_business_name":"Store A Ltd","address_line_1":"1 Alpha Road","city":"London","country_code":"GB","country_name":"United Kingdom","contact_email":"a@example.test"}',true,true,now()),
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  '{"legal_business_name":"Store B LLC","address_line_1":"2 Beta Street","city":"New York","country_code":"US","country_name":"United States","contact_email":"b@example.test"}',true,true,now());

DO $assert$
DECLARE a jsonb; b jsonb; html_a text; html_b text;
BEGIN
 a:=henvalt.control_plane_get_sender_profile('store-a.myshopify.com');
 b:=henvalt.control_plane_get_sender_profile('store-b.myshopify.com');
 IF a->'profile'->>'legal_business_name'<>'Store A Ltd' THEN RAISE EXCEPTION 'Store A profile lookup crossed connection'; END IF;
 IF b->'profile'->>'legal_business_name'<>'Store B LLC' THEN RAISE EXCEPTION 'Store B profile lookup crossed connection'; END IF;
 html_a:=henvalt.render_shopify_sender_identity_footer('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','<html><body>Hello</body></html>');
 html_b:=henvalt.render_shopify_sender_identity_footer('cccccccc-cccc-4ccc-8ccc-cccccccccccc','<html><body>Hello</body></html>');
 IF position('Store A Ltd' in html_a)=0 OR position('Store B LLC' in html_a)>0 THEN RAISE EXCEPTION 'Store A footer is not isolated'; END IF;
 IF position('Store B LLC' in html_b)=0 OR position('Store A Ltd' in html_b)>0 THEN RAISE EXCEPTION 'Store B footer is not isolated'; END IF;
END
$assert$;

CREATE TRIGGER trg_sender_footer BEFORE INSERT OR UPDATE OF body ON henvalt.messages
FOR EACH ROW EXECUTE FUNCTION henvalt.messages_append_sender_identity_footer();
INSERT INTO henvalt.messages(id,tenant_id,intervention_id,channel,body) VALUES
 ('ffffffff-ffff-4fff-8fff-ffffffffffff','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','dddddddd-dddd-4ddd-8ddd-dddddddddddd','EMAIL','<html><body>Store A message</body></html>'),
 ('12121212-1212-4212-8212-121212121212','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','EMAIL','<html><body>Store B message</body></html>');
DO $assert$
DECLARE a text; b text;
BEGIN
 SELECT body INTO a FROM henvalt.messages WHERE id='ffffffff-ffff-4fff-8fff-ffffffffffff';
 SELECT body INTO b FROM henvalt.messages WHERE id='12121212-1212-4212-8212-121212121212';
 IF position('Store A Ltd' in a)=0 OR position('Store B LLC' in a)>0 THEN RAISE EXCEPTION 'Message trigger used wrong Store A profile'; END IF;
 IF position('Store B LLC' in b)=0 OR position('Store A Ltd' in b)>0 THEN RAISE EXCEPTION 'Message trigger used wrong Store B profile'; END IF;
END
$assert$;

-- Body updates must rebuild the footer from the currently confirmed profile.
UPDATE henvalt.messages
   SET body='<html><body>Updated Store A message</body></html>'
 WHERE id='ffffffff-ffff-4fff-8fff-ffffffffffff';
DO $assert$
DECLARE a text;
BEGIN
 SELECT body INTO a FROM henvalt.messages WHERE id='ffffffff-ffff-4fff-8fff-ffffffffffff';
 IF position('Updated Store A message' in a)=0 OR position('Store A Ltd' in a)=0
    OR position('Store B LLC' in a)>0 THEN
   RAISE EXCEPTION 'Message UPDATE did not rebuild the exact connection footer';
 END IF;
END
$assert$;

-- Even a forged old marker cannot bypass an incomplete/unconfirmed profile.
UPDATE henvalt.shopify_sender_profiles
   SET complete=false, postal_address_present=false, confirmed_at=NULL
 WHERE shopify_connection_id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
DO $assert$
BEGIN
  BEGIN
    PERFORM henvalt.render_shopify_sender_identity_footer(
      'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
      '<div data-henvalt-sender-footer="v1"><p>Forged legal footer</p></div>'
    );
    RAISE EXCEPTION 'Incomplete profile unexpectedly rendered';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='Incomplete profile unexpectedly rendered' THEN RAISE; END IF;
    IF SQLERRM <> 'SHOPIFY_SENDER_PROFILE_INCOMPLETE' THEN RAISE; END IF;
  END;
END
$assert$;

DO $assert$
BEGIN
 BEGIN
  PERFORM henvalt.render_shopify_sender_identity_footer(NULL,'<p>no connection</p>');
  RAISE EXCEPTION 'Null connection unexpectedly rendered footer';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM='Null connection unexpectedly rendered footer' THEN RAISE; END IF;
 END;
END
$assert$;

\echo 'PASS: per-connection sender profile isolation PostgreSQL 17 fixture (synthetic only)'
