-- Shopify delivery identity is the per-delivery Webhook-Id, scoped to a
-- verified connection. Payload hashes validate reuse of that identity; they
-- must never deduplicate distinct deliveries. Candidate only: validate the
-- complete migration chain and staging acceptance before any deployment.

BEGIN;

CREATE TABLE IF NOT EXISTS henvalt.shopify_webhook_delivery_receipts (
  shopify_connection_id uuid NOT NULL REFERENCES henvalt.shopify_connections(id) ON DELETE CASCADE,
  tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id) ON DELETE CASCADE,
  delivery_id text NOT NULL CHECK (length(btrim(delivery_id)) BETWEEN 1 AND 200),
  topic text NOT NULL CHECK (topic IN (
    'orders/create','orders/updated','orders/paid','orders/cancelled',
    'refunds/create','order_transactions/create','checkouts/create',
    'checkouts/update','carts/create','carts/update',
    'customers_email_marketing_consent/update','app/uninstalled'
  )),
  payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
  shopify_event_id text,
  webhook_event_id uuid NOT NULL,
  correlation_id uuid,
  received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (shopify_connection_id, delivery_id)
);

ALTER TABLE henvalt.shopify_webhook_delivery_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE henvalt.shopify_webhook_delivery_receipts
  FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS henvalt.shopify_webhook_delivery_conflicts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shopify_connection_id uuid NOT NULL REFERENCES henvalt.shopify_connections(id) ON DELETE CASCADE,
  tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id) ON DELETE CASCADE,
  delivery_id text NOT NULL CHECK (length(btrim(delivery_id)) BETWEEN 1 AND 200),
  existing_webhook_event_id uuid NOT NULL,
  existing_topic text NOT NULL,
  existing_payload_sha256 text,
  incoming_topic text NOT NULL,
  incoming_payload_sha256 text NOT NULL CHECK (incoming_payload_sha256 ~ '^[0-9a-f]{64}$'),
  detected_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (shopify_connection_id, delivery_id, incoming_topic, incoming_payload_sha256)
);

ALTER TABLE henvalt.shopify_webhook_delivery_conflicts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE henvalt.shopify_webhook_delivery_conflicts
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION henvalt.reject_shopify_webhook_delivery_ledger_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
BEGIN
  RAISE EXCEPTION 'SHOPIFY_WEBHOOK_DELIVERY_LEDGER_IS_APPEND_ONLY'
    USING ERRCODE = '55000';
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.reject_shopify_webhook_delivery_ledger_mutation()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS shopify_webhook_delivery_receipts_append_only
  ON henvalt.shopify_webhook_delivery_receipts;
CREATE TRIGGER shopify_webhook_delivery_receipts_append_only
BEFORE UPDATE OR DELETE ON henvalt.shopify_webhook_delivery_receipts
FOR EACH ROW EXECUTE FUNCTION henvalt.reject_shopify_webhook_delivery_ledger_mutation();

DROP TRIGGER IF EXISTS shopify_webhook_delivery_conflicts_append_only
  ON henvalt.shopify_webhook_delivery_conflicts;
CREATE TRIGGER shopify_webhook_delivery_conflicts_append_only
BEFORE UPDATE OR DELETE ON henvalt.shopify_webhook_delivery_conflicts
FOR EACH ROW EXECUTE FUNCTION henvalt.reject_shopify_webhook_delivery_ledger_mutation();

CREATE OR REPLACE FUNCTION henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS TABLE (
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_bytes bytea;
  v_raw_payload jsonb;
  v_payload_sha256 text;
  v_effective_source_event_id text;
  v_effective_idempotency_key text;
  v_existing henvalt.webhook_events%ROWTYPE;
  v_receipt henvalt.shopify_webhook_delivery_receipts%ROWTYPE;
  v_ingest record;
  v_existing_hash text;
  v_existing_topic text;
  v_event_id text;
BEGIN
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));
  IF p_ingress_token_hash IS NULL OR p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     OR v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     OR p_topic IS NULL OR p_topic NOT IN (
       'orders/create','orders/updated','orders/paid','orders/cancelled',
       'refunds/create','order_transactions/create','checkouts/create',
       'checkouts/update','carts/create','carts/update',
       'customers_email_marketing_consent/update','app/uninstalled'
     )
     OR NULLIF(btrim(p_delivery_id), '') IS NULL OR length(p_delivery_id) > 200
     OR NULLIF(btrim(p_raw_body_base64), '') IS NULL OR p_payload IS NULL THEN
    RETURN QUERY SELECT 422, 'malformed_event', NULL::uuid, NULL::uuid,
      NULL::uuid, NULL::henvalt.job_status, NULL::boolean, NULL::boolean,
      NULL::text, NULL::uuid;
    RETURN;
  END IF;

  BEGIN
    v_raw_bytes := decode(p_raw_body_base64, 'base64');
    v_raw_payload := convert_from(v_raw_bytes, 'UTF8')::jsonb;
    v_payload_sha256 := encode(extensions.digest(v_raw_bytes, 'sha256'), 'hex');
  EXCEPTION WHEN OTHERS THEN
    RETURN QUERY SELECT 422, 'malformed_event', NULL::uuid, NULL::uuid,
      NULL::uuid, NULL::henvalt.job_status, NULL::boolean, NULL::boolean,
      NULL::text, NULL::uuid;
    RETURN;
  END;

  IF jsonb_typeof(v_raw_payload) IS DISTINCT FROM 'object'
     OR v_raw_payload IS DISTINCT FROM p_payload
     OR v_payload_sha256 !~ '^[0-9a-f]{64}$' THEN
    RETURN QUERY SELECT 422, 'malformed_event', NULL::uuid, NULL::uuid,
      NULL::uuid, NULL::henvalt.job_status, NULL::boolean, NULL::boolean,
      NULL::text, NULL::uuid;
    RETURN;
  END IF;

  SELECT sc.id, sc.tenant_id
    INTO v_connection_id, v_tenant_id
    FROM henvalt.shopify_connections sc
    JOIN henvalt.tenants t ON t.id = sc.tenant_id
    JOIN henvalt.shopify_webhook_ingress_capabilities cap
      ON cap.shopify_connection_id = sc.id
     AND cap.tenant_id = sc.tenant_id
     AND cap.topic = p_topic
     AND cap.token_hash = p_ingress_token_hash
   WHERE lower(sc.shop_domain) = v_shop_domain
     AND sc.active = true
     AND t.status = 'ACTIVE'
   FOR SHARE OF sc, t, cap;

  IF NOT FOUND OR v_connection_id IS NULL OR v_tenant_id IS NULL THEN
    RETURN QUERY SELECT 404, 'unknown_connection', NULL::uuid, NULL::uuid,
      NULL::uuid, NULL::henvalt.job_status, NULL::boolean, NULL::boolean,
      NULL::text, NULL::uuid;
    RETURN;
  END IF;

  -- Serialize every delivery-ID decision, regardless of topic or payload.
  -- X-Shopify-Event-Id is retained as correlation metadata, never as a dedupe key.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'shopify-delivery:' || v_connection_id::text || ':' || p_delivery_id, 0
  ));

  v_event_id := NULLIF(left(coalesce(p_metadata->>'shopify_event_id', ''), 200), '');

  SELECT *
    INTO v_receipt
    FROM henvalt.shopify_webhook_delivery_receipts r
   WHERE r.shopify_connection_id = v_connection_id
     AND r.delivery_id = p_delivery_id
   FOR UPDATE;

  IF FOUND THEN
    IF v_receipt.tenant_id IS DISTINCT FROM v_tenant_id
       OR v_receipt.topic IS DISTINCT FROM p_topic
       OR v_receipt.payload_sha256 IS DISTINCT FROM v_payload_sha256 THEN
      INSERT INTO henvalt.shopify_webhook_delivery_conflicts(
        shopify_connection_id, tenant_id, delivery_id, existing_webhook_event_id,
        existing_topic, existing_payload_sha256, incoming_topic, incoming_payload_sha256
      ) VALUES (
        v_connection_id, v_tenant_id, p_delivery_id, v_receipt.webhook_event_id,
        v_receipt.topic, v_receipt.payload_sha256, p_topic, v_payload_sha256
      ) ON CONFLICT DO NOTHING;

      RETURN QUERY SELECT 200, 'delivery_identity_conflict', v_tenant_id,
        v_receipt.webhook_event_id, NULL::uuid, NULL::henvalt.job_status,
        true, false, 'CONFLICT'::text, v_receipt.correlation_id;
      RETURN;
    END IF;

    SELECT * INTO v_existing
      FROM henvalt.webhook_events w
     WHERE w.id = v_receipt.webhook_event_id
     FOR UPDATE;

    -- The receipt is a durable tombstone. If normal event retention has
    -- removed the event row, acknowledge the already accepted delivery.
    IF NOT FOUND THEN
      RETURN QUERY SELECT 200, 'duplicate', v_tenant_id,
        v_receipt.webhook_event_id, NULL::uuid, NULL::henvalt.job_status,
        true, false, 'PROCESSED'::text, v_receipt.correlation_id;
      RETURN;
    END IF;

    v_effective_source_event_id := v_existing.source_event_id;
    v_effective_idempotency_key := v_existing.idempotency_key;
    v_correlation_id := coalesce(v_receipt.correlation_id, gen_random_uuid());
  ELSE
    -- Compatibility bridge for events accepted before this receipt ledger.
    -- A legacy row without the raw-body hash cannot prove same-delivery identity
    -- and is treated as a conflict rather than silently replayed.
    SELECT * INTO v_existing
      FROM henvalt.webhook_events w
     WHERE w.tenant_id = v_tenant_id
       AND w.source = 'shopify'
       AND w.shopify_connection_id = v_connection_id
       AND w.metadata->>'shopify_webhook_id' = p_delivery_id
     ORDER BY w.received_at DESC
     LIMIT 1
     FOR UPDATE;

    IF FOUND THEN
      v_existing_hash := NULLIF(v_existing.metadata->>'shopify_payload_sha256', '');
      v_existing_topic := coalesce(v_existing.metadata->>'shopify_topic', v_existing.topic);

      IF v_existing_topic IS DISTINCT FROM p_topic
         OR v_existing_hash IS DISTINCT FROM v_payload_sha256 THEN
        INSERT INTO henvalt.shopify_webhook_delivery_conflicts(
          shopify_connection_id, tenant_id, delivery_id, existing_webhook_event_id,
          existing_topic, existing_payload_sha256, incoming_topic, incoming_payload_sha256
        ) VALUES (
          v_connection_id, v_tenant_id, p_delivery_id, v_existing.id,
          coalesce(v_existing_topic, 'unknown'), v_existing_hash, p_topic, v_payload_sha256
        ) ON CONFLICT DO NOTHING;

        RETURN QUERY SELECT 200, 'delivery_identity_conflict', v_tenant_id,
          v_existing.id, NULL::uuid, NULL::henvalt.job_status,
          true, false, 'CONFLICT'::text, NULL::uuid;
        RETURN;
      END IF;

      v_effective_source_event_id := v_existing.source_event_id;
      v_effective_idempotency_key := v_existing.idempotency_key;
      v_correlation_id := coalesce(
        NULLIF(v_existing.metadata->>'correlation_id', '')::uuid,
        gen_random_uuid()
      );
    ELSE
      v_effective_source_event_id :=
        'shopify-connection:' || v_connection_id::text || ':delivery:' || p_delivery_id;
      v_effective_idempotency_key :=
        'shopify-connection:' || v_connection_id::text || ':delivery:' || p_delivery_id;
      v_correlation_id := gen_random_uuid();
    END IF;
  END IF;

  SELECT * INTO v_ingest
    FROM henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      v_effective_source_event_id,
      p_topic,
      v_effective_idempotency_key,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'shopify_payload_sha256', v_payload_sha256,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  IF NOT FOUND OR v_ingest.webhook_id IS NULL THEN
    RAISE EXCEPTION 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      USING ERRCODE = '55000';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM henvalt.shopify_webhook_delivery_receipts r
     WHERE r.shopify_connection_id = v_connection_id
       AND r.delivery_id = p_delivery_id
  ) THEN
    INSERT INTO henvalt.shopify_webhook_delivery_receipts(
      shopify_connection_id, tenant_id, delivery_id, topic, payload_sha256,
      shopify_event_id, webhook_event_id, correlation_id
    ) VALUES (
      v_connection_id, v_tenant_id, p_delivery_id, p_topic, v_payload_sha256,
      v_event_id, v_ingest.webhook_id, v_correlation_id
    );
  END IF;

  IF v_ingest.processing_status = 'PROCESSED' THEN
    RETURN QUERY SELECT 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      NULL::uuid, NULL::henvalt.job_status, true, false,
      v_ingest.processing_status, v_correlation_id;
    RETURN;
  END IF;

  IF v_ingest.replay_job_id IS NULL OR v_ingest.replay_job_status NOT IN (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) THEN
    RAISE EXCEPTION 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      USING ERRCODE = '55000';
  END IF;

  RETURN QUERY SELECT 200,
    CASE WHEN v_ingest.is_duplicate THEN 'replay_accepted' ELSE 'accepted' END,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate,
    v_ingest.should_process, v_ingest.processing_status, v_correlation_id;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.receive_shopify_webhook_capability_v1(
  text, text, text, text, text, jsonb, jsonb
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.receive_shopify_webhook_capability_v1(
  text, text, text, text, text, jsonb, jsonb
) TO service_role;

COMMENT ON TABLE henvalt.shopify_webhook_delivery_receipts IS
  'Append-only per-connection Shopify delivery identity ledger keyed by X-Shopify-Webhook-Id. Payload hash validates reuse of one delivery ID; it does not deduplicate different delivery IDs.';
COMMENT ON TABLE henvalt.shopify_webhook_delivery_conflicts IS
  'Append-only evidence of conflicting reuse of one per-connection Shopify delivery ID. Raw payloads are not copied here.';
COMMENT ON FUNCTION henvalt.receive_shopify_webhook_capability_v1(
  text, text, text, text, text, jsonb, jsonb
) IS
  'Verifies exact per-connection/topic ingress capability and raw-body identity, then deduplicates only by connection plus X-Shopify-Webhook-Id. X-Shopify-Event-Id is correlation-only. Valid delivery-ID conflicts are durably recorded and acknowledged with HTTP 200.';

COMMIT;
