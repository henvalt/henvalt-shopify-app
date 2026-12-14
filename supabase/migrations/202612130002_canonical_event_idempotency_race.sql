-- Integrated from PR #62 (9a0afe079c4d2d2fc1519835b6dc19a438a150f3), preserving its atomic insertion design.
-- Requires 202611260005/6 captured connection lineage and the existing tenant/key unique index.
BEGIN;
-- Make canonical event ingestion safe under concurrent duplicate delivery.
--
-- The unique index on (tenant_id, idempotency_key) is the serialization
-- boundary. INSERT .. ON CONFLICT waits for a concurrent winner; under
-- READ COMMITTED the following SELECT sees the committed winner and returns
-- its event id instead of surfacing a unique-constraint error.
--
-- At stronger transaction isolation levels PostgreSQL may raise a
-- serialization failure; callers must retry the transaction in that case.

CREATE OR REPLACE FUNCTION henvalt.upsert_canonical_event(
  p_tenant_id uuid,
  p_webhook_event_id uuid,
  p_event_type text,
  p_event_class henvalt.event_class,
  p_source text,
  p_source_event_id text,
  p_customer_reference text,
  p_email text,
  p_anonymous_reference text,
  p_session_reference text,
  p_occurred_at timestamp with time zone,
  p_value_at_risk numeric,
  p_currency character,
  p_payload jsonb,
  p_metadata jsonb,
  p_idempotency_key text,
  p_correlation_id uuid DEFAULT NULL::uuid
)
RETURNS TABLE(event_id uuid, is_duplicate boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_correlation uuid;
  v_existing record;
  v_connection uuid;
BEGIN
  -- Shopify writes are accepted only for the exact captured, still-active inbox connection.
  -- The fenced wrapper continues to enforce lease and inbox binding.
  IF p_source = 'shopify' THEN
    SELECT w.shopify_connection_id INTO v_connection
    FROM henvalt.webhook_events w
    JOIN henvalt.shopify_connections sc ON sc.id = w.shopify_connection_id
      AND sc.tenant_id = w.tenant_id AND sc.active IS TRUE
    JOIN henvalt.tenants t ON t.id = w.tenant_id AND t.status = 'ACTIVE'
    WHERE w.id = p_webhook_event_id AND w.tenant_id = p_tenant_id AND w.source = 'shopify';
    IF v_connection IS NULL THEN
      RAISE EXCEPTION 'CANONICAL_EVENT_ACTIVE_WEBHOOK_CONNECTION_REQUIRED' USING ERRCODE = '23514';
    END IF;
  END IF;
  v_correlation := COALESCE(p_correlation_id, gen_random_uuid());

  INSERT INTO henvalt.canonical_events (
    tenant_id,
    webhook_event_id,
    event_type,
    event_class,
    source,
    source_event_id,
    customer_reference,
    email,
    anonymous_reference,
    session_reference,
    occurred_at,
    value_at_risk,
    currency,
    payload,
    metadata,
    idempotency_key,
    correlation_id
  )
  VALUES (
    p_tenant_id,
    p_webhook_event_id,
    p_event_type,
    p_event_class,
    p_source,
    p_source_event_id,
    p_customer_reference,
    p_email,
    p_anonymous_reference,
    p_session_reference,
    p_occurred_at,
    p_value_at_risk,
    p_currency,
    COALESCE(p_payload, '{}'::jsonb),
    COALESCE(p_metadata, '{}'::jsonb),
    p_idempotency_key,
    v_correlation
  )
  ON CONFLICT (tenant_id, idempotency_key) DO NOTHING
  RETURNING id INTO event_id;

  IF event_id IS NULL THEN
    SELECT ce.id, ce.source, ce.webhook_event_id, ce.shopify_connection_id,
           ce.source_event_id, ce.event_type, ce.event_class, ce.payload
      INTO v_existing
      FROM henvalt.canonical_events AS ce
     WHERE ce.tenant_id = p_tenant_id
       AND ce.idempotency_key = p_idempotency_key;

    IF NOT FOUND THEN
      RAISE EXCEPTION
        'Canonical event conflict did not resolve to an existing idempotency row'
        USING ERRCODE = '40001';
    END IF;

    -- A duplicate is not permission to substitute another Shopify delivery or shop.
    -- Non-Shopify callers retain their existing tenant/key replay contract.
    IF p_source = 'shopify' OR v_existing.source = 'shopify' THEN
      IF p_source IS DISTINCT FROM 'shopify'
         OR v_existing.source IS DISTINCT FROM 'shopify'
         OR v_existing.webhook_event_id IS DISTINCT FROM p_webhook_event_id
         OR v_existing.shopify_connection_id IS DISTINCT FROM v_connection
         OR v_existing.source_event_id IS DISTINCT FROM p_source_event_id
         OR v_existing.event_type IS DISTINCT FROM p_event_type
         OR v_existing.event_class IS DISTINCT FROM p_event_class
         OR v_existing.payload IS DISTINCT FROM COALESCE(p_payload, '{}'::jsonb) THEN
        RAISE EXCEPTION 'CANONICAL_EVENT_IDEMPOTENCY_IDENTITY_MISMATCH' USING ERRCODE = '23514';
      END IF;
    END IF;
    event_id := v_existing.id;
    is_duplicate := true;
  ELSE
    is_duplicate := false;
  END IF;

  RETURN NEXT;
END;
$function$;

-- Preserve the observed production/staging execution boundary on fresh creation as well.
REVOKE ALL ON FUNCTION henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamptz,numeric,character,jsonb,jsonb,text,uuid) TO service_role;
COMMIT;
