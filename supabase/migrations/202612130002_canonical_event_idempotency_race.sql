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
SET search_path TO 'henvalt', 'public'
AS $function$
DECLARE
  v_correlation uuid;
BEGIN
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
    SELECT ce.id
      INTO event_id
      FROM henvalt.canonical_events AS ce
     WHERE ce.tenant_id = p_tenant_id
       AND ce.idempotency_key = p_idempotency_key;

    IF event_id IS NULL THEN
      RAISE EXCEPTION
        'Canonical event conflict did not resolve to an existing idempotency row'
        USING ERRCODE = '40001';
    END IF;

    is_duplicate := true;
  ELSE
    is_duplicate := false;
  END IF;

  RETURN NEXT;
END;
$function$;
