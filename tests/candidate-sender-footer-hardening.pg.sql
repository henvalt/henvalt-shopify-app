\set ON_ERROR_STOP on
CREATE SCHEMA henvalt;
CREATE TABLE henvalt.messages (
  id integer PRIMARY KEY,
  delivery_request_id integer,
  body text NOT NULL
);
CREATE TABLE henvalt.delivery_requests (
  id integer PRIMARY KEY,
  status text NOT NULL,
  provider_claimed_at timestamptz
);

CREATE OR REPLACE FUNCTION henvalt.render_shopify_sender_identity_footer(
  p_shopify_connection_id uuid,
  p_html text
)
RETURNS text
LANGUAGE plpgsql
AS $function$
DECLARE
  v_html text := COALESCE(p_html,'');
BEGIN
  v_html := regexp_replace(
    v_html,
    '<div[^>]*data-henvalt-sender-footer="v1"[^>]*>.*?</div>',
    '',
    'gis'
  );
  IF position('data-henvalt-sender-footer=' in lower(v_html)) > 0 THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RESERVED_MARKER_INVALID';
  END IF;
  RETURN v_html || '<div data-henvalt-sender-footer="v1">current footer</div>';
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_update_sender_profile(
  p_shop text,
  p_profile jsonb
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
  UPDATE henvalt.messages m
  SET body=regexp_replace(m.body, '<div[^>]*data-henvalt-sender-footer="v1"[^>]*>.*?</div>', '', 'gis')
  WHERE EXISTS (
    SELECT 1
    FROM henvalt.delivery_requests dr
    WHERE dr.id=m.delivery_request_id
      AND dr.status='PENDING' AND dr.provider_claimed_at IS NULL
  );
END;
$function$;

INSERT INTO henvalt.messages(id,delivery_request_id,body) VALUES
  (1,10,'<main><div><p>nested</p></div></main>'),
  (2,11,'pending body with <div data-henvalt-sender-footer="v1">old</div>');
INSERT INTO henvalt.delivery_requests(id,status,provider_claimed_at) VALUES
  (10,'PENDING',NULL),(11,'PENDING',NULL);

\ir ../supabase/migrations/20261206120000_harden_sender_footer_marker_handling.sql

DO $assert$
DECLARE
  v_rendered text;
  v_definition text;
  v_body text;
BEGIN
  v_rendered := henvalt.render_shopify_sender_identity_footer(
    '11111111-1111-4111-8111-111111111111',
    '<main><div><p>nested</p></div></main>'
  );
  IF position('<main><div><p>nested</p></div></main>' IN v_rendered)=0 THEN
    RAISE EXCEPTION 'nested HTML was changed';
  END IF;
  IF position('current footer' IN v_rendered)=0 THEN
    RAISE EXCEPTION 'fresh footer was not appended';
  END IF;

  BEGIN
    PERFORM henvalt.render_shopify_sender_identity_footer(
      '11111111-1111-4111-8111-111111111111',
      '<p>attacker</p><div data-henvalt-sender-footer="v1">forged</div>'
    );
    RAISE EXCEPTION 'reserved marker unexpectedly accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'SENDER_FOOTER_RESERVED_MARKER_INVALID' THEN RAISE; END IF;
  END;

  v_definition := pg_get_functiondef('henvalt.control_plane_update_sender_profile(text,jsonb)'::regprocedure);
  IF position('SET body=regexp_replace(m.body' IN v_definition)>0 THEN
    RAISE EXCEPTION 'profile updater still rewrites stored message bodies';
  END IF;

  PERFORM henvalt.control_plane_update_sender_profile('shop.example','{}'::jsonb);
  SELECT body INTO v_body FROM henvalt.messages WHERE id=2;
  IF v_body <> 'pending body with <div data-henvalt-sender-footer="v1">old</div>' THEN
    RAISE EXCEPTION 'profile updater mutated stored message body';
  END IF;
END;
$assert$;

SELECT 'sender footer hardening PostgreSQL acceptance passed' AS result;
