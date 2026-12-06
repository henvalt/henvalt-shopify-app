-- HENVALT sender-footer marker hardening.
-- Candidate only: fail closed on any caller-supplied reserved marker and stop
-- mutating stored message bodies with an unbalanced HTML regular expression.
-- Apply only after the complete candidate migration chain has been reviewed.

BEGIN;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_old text;
  v_new text;
BEGIN
  v_oid := to_regprocedure('henvalt.render_shopify_sender_identity_footer(uuid,text)');
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RENDERER_MISSING';
  END IF;

  v_definition := pg_get_functiondef(v_oid);
  IF position('SENDER_FOOTER_RESERVED_MARKER_INVALID' IN v_definition) = 0
     OR position('regexp_replace(' IN v_definition) = 0 THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RENDERER_UNEXPECTED_DEFINITION';
  END IF;

  v_old := $old$
  v_html := regexp_replace(
    v_html,
    '<div[^>]*data-henvalt-sender-footer="v1"[^>]*>.*?</div>',
    '',
    'gis'
  );
  IF position('data-henvalt-sender-footer=' in lower(v_html)) > 0 THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RESERVED_MARKER_INVALID';
  END IF;
$old$;
  v_new := $new$
  -- Reserved markers are never accepted from message content. In particular,
  -- do not attempt to remove nested HTML with a non-balanced regular expression.
  IF position('data-henvalt-sender-footer' in lower(v_html)) > 0 THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RESERVED_MARKER_INVALID';
  END IF;
$new$;

  v_patched := replace(v_definition, v_old, v_new);
  IF v_patched = v_definition THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RENDERER_PATCH_ANCHOR_MISMATCH';
  END IF;
  EXECUTE v_patched;
END;
$patch$;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_pattern text;
BEGIN
  v_oid := to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)');
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_RPC_MISSING';
  END IF;

  v_definition := pg_get_functiondef(v_oid);
  v_pattern := $regex$(?s)  UPDATE henvalt\.messages m\s+SET body=regexp_replace\(m\.body,.*?AND dr\.status='PENDING' AND dr\.provider_claimed_at IS NULL;$regex$;

  IF v_definition !~ v_pattern THEN
    RAISE EXCEPTION 'SENDER_PROFILE_MESSAGE_CLEANUP_PATCH_ANCHOR_MISMATCH';
  END IF;

  v_patched := regexp_replace(
    v_definition,
    v_pattern,
    '  -- Stored message bodies are immutable here. The send-time renderer rejects reserved markers and appends a fresh connection-scoped footer.',
    ''
  );
  IF v_patched = v_definition
     OR position('SET body=regexp_replace(m.body' IN v_patched) > 0 THEN
    RAISE EXCEPTION 'SENDER_PROFILE_MESSAGE_CLEANUP_PATCH_FAILED';
  END IF;

  EXECUTE v_patched;
END;
$patch$;

COMMIT;
