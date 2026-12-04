-- Connection-scoped browse/cart advancement checks for delivery authorization.
-- Depends on the candidate connection-lineage columns on canonical_events,
-- checkouts, and sessions. Existing unscoped evidence fails closed.
BEGIN;

CREATE OR REPLACE FUNCTION henvalt.browse_opportunity_advanced(
  p_tenant_id uuid,
  p_shopify_connection_id uuid,
  p_session_reference text,
  p_source_event_id uuid,
  p_fallback_at timestamptz DEFAULT NULL
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'henvalt', 'pg_temp'
AS $function$
  WITH source_event AS (
    SELECT e.occurred_at
    FROM henvalt.canonical_events e
    WHERE e.tenant_id = p_tenant_id
      AND e.shopify_connection_id = p_shopify_connection_id
      AND e.id = p_source_event_id
    LIMIT 1
  ),
  boundary AS (
    SELECT COALESCE((SELECT occurred_at FROM source_event), p_fallback_at) AS occurred_at
  )
  SELECT p_tenant_id IS NOT NULL
    AND p_shopify_connection_id IS NOT NULL
    AND NULLIF(btrim(p_session_reference), '') IS NOT NULL
    AND (
      -- A source event that cannot be proven to belong to this connection
      -- makes the boundary ambiguous; stop the send for review.
      (p_source_event_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM source_event))
      OR EXISTS (
        SELECT 1
        FROM henvalt.canonical_events later
        CROSS JOIN boundary b
        WHERE later.tenant_id = p_tenant_id
          AND later.session_reference = p_session_reference
          AND later.source = 'SHOPIFY_WEB_PIXEL'
          AND later.occurred_at > COALESCE(b.occurred_at, '-infinity'::timestamptz)
          AND upper(later.event_type) IN ('PRODUCT_ADDED_TO_CART', 'CHECKOUT_STARTED')
          AND (
            later.shopify_connection_id = p_shopify_connection_id
            OR later.shopify_connection_id IS NULL
          )
      )
      OR EXISTS (
        SELECT 1
        FROM henvalt.checkouts ck
        CROSS JOIN boundary b
        WHERE ck.tenant_id = p_tenant_id
          AND (
            ck.shopify_connection_id = p_shopify_connection_id
            OR ck.shopify_connection_id IS NULL
          )
          AND (
            ck.session_reference = p_session_reference
            OR EXISTS (
              SELECT 1
              FROM henvalt.session_aliases sa
              JOIN henvalt.sessions s
                ON s.tenant_id = sa.tenant_id
               AND s.session_reference = sa.session_reference
              WHERE sa.tenant_id = ck.tenant_id
                AND sa.alias_reference = ck.metadata->>'cart_token'
                AND sa.session_reference = p_session_reference
                AND (
                  s.shopify_connection_id = p_shopify_connection_id
                  OR s.shopify_connection_id IS NULL
                )
            )
          )
          AND greatest(ck.created_at, ck.updated_at)
              >= COALESCE(b.occurred_at, '-infinity'::timestamptz)
      )
    );
$function$;

REVOKE ALL ON FUNCTION henvalt.browse_opportunity_advanced(uuid, uuid, text, uuid, timestamptz) FROM PUBLIC;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_old text := E'henvalt.browse_opportunity_advanced(\n      v_opportunity.tenant_id,\n      v_opportunity.metadata->>''session_reference'',';
  v_new text := E'henvalt.browse_opportunity_advanced(\n      v_opportunity.tenant_id,\n      v_request.shopify_connection_id,\n      v_opportunity.metadata->>''session_reference'',';
BEGIN
  v_oid := to_regprocedure(
    'henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)'
  );
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'EXACT_CONNECTION_AUTHORIZATION_RPC_MISSING';
  END IF;

  v_definition := pg_get_functiondef(v_oid);
  IF position(v_new IN v_definition) > 0 THEN
    RAISE EXCEPTION 'BROWSE_CONNECTION_SCOPE_ALREADY_PATCHED';
  END IF;

  v_patched := replace(v_definition, v_old, v_new);
  IF v_patched = v_definition OR position(v_new IN v_patched) = 0 THEN
    RAISE EXCEPTION 'BROWSE_CONNECTION_SCOPE_PATCH_ANCHOR_MISMATCH';
  END IF;

  EXECUTE v_patched;
END;
$patch$;

COMMIT;
