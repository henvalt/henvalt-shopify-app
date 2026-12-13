\set ON_ERROR_STOP on

-- Runs after candidate-production-mailersend-egress.pg.sql has applied the
-- candidate migration in a disposable PostgreSQL 17 database. Mirrors the
-- diagnostic report in docs/MAILERSEND_RESERVATION_RECONCILIATION_RUNBOOK.md.
-- Add the production-lineage evidence objects not needed by the core migration
-- fixture but required by the report query.
ALTER TABLE henvalt.delivery_requests
  ADD COLUMN IF NOT EXISTS provider_message_id text;

CREATE TABLE IF NOT EXISTS henvalt.provider_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  provider text NOT NULL,
  event_hash text NOT NULL,
  event_type text NOT NULL,
  provider_message_id text,
  recipient_email text,
  tenant_id uuid,
  delivery_request_id uuid,
  occurred_at timestamptz,
  payload jsonb,
  processed_at timestamptz,
  processing_result jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO henvalt.delivery_requests(
  id, tenant_id, recipient_reference, status, channel, provider, provider_claimed_at
) VALUES
  ('10000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000001','report-positive@example.test','ACCEPTED','EMAIL','mailersend',now()),
  ('10000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000001','report-ambiguous@example.test','UNKNOWN','EMAIL','mailersend',now()),
  ('10000000-0000-0000-0000-000000000003','00000000-0000-0000-0000-000000000001','report-no-evidence@example.test','UNKNOWN','EMAIL','mailersend',NULL);

INSERT INTO henvalt.mailersend_email_usage_reservations(
  tenant_id, delivery_request_id, reserved_at, state
) VALUES
  ('00000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001',now()-interval '10 minutes','RESERVED'),
  ('00000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000002',now()-interval '10 minutes','RESERVED'),
  ('00000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000003',now()-interval '10 minutes','RESERVED');

INSERT INTO henvalt.delivery_attempts(
  id, tenant_id, delivery_request_id, attempt_number, provider,
  provider_message_id, state, attempted_at
) VALUES (
  '20000000-0000-0000-0000-000000000001',
  '00000000-0000-0000-0000-000000000001',
  '10000000-0000-0000-0000-000000000001',
  1,'mailersend','report-provider-message','ACCEPTED',now()-interval '9 minutes'
);

INSERT INTO henvalt.email_usage_measurements(
  tenant_id, delivery_attempt_id, billable_units
) VALUES (
  '00000000-0000-0000-0000-000000000001',
  '20000000-0000-0000-0000-000000000001',
  1
);

INSERT INTO henvalt.provider_events(
  provider,event_hash,event_type,provider_message_id,tenant_id,
  delivery_request_id,occurred_at,processed_at
) VALUES (
  'mailersend','report-fixture-event','activity.sent','report-provider-message',
  '00000000-0000-0000-0000-000000000001',
  '10000000-0000-0000-0000-000000000001',
  now()-interval '8 minutes',now()-interval '8 minutes'
);

CREATE TEMP TABLE reconciliation_report_test AS
WITH reservation_evidence AS (
  SELECT
    r.tenant_id,
    r.delivery_request_id,
    r.reserved_at,
    r.updated_at AS reservation_updated_at,
    r.state AS reservation_state,
    dr.status AS delivery_status,
    dr.provider_claimed_at,
    dr.provider_message_id,
    COALESCE(a.attempt_count, 0) AS attempt_count,
    COALESCE(a.post_handoff_attempt_count, 0) AS post_handoff_attempt_count,
    a.attempt_states,
    a.latest_attempt_state,
    a.latest_error_class,
    a.latest_provider_message_id,
    COALESCE(m.measurement_count, 0) AS measurement_count,
    COALESCE(m.measured_units, 0) AS measured_units,
    COALESCE(p.provider_event_count, 0) AS provider_event_count,
    COALESCE(p.post_handoff_event_count, 0) AS post_handoff_event_count,
    p.provider_event_types,
    p.latest_provider_event_at
  FROM henvalt.mailersend_email_usage_reservations r
  LEFT JOIN henvalt.delivery_requests dr
    ON dr.id = r.delivery_request_id
   AND dr.tenant_id = r.tenant_id
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS attempt_count,
      count(*) FILTER (
        WHERE da.state IN ('ACCEPTED','DELIVERED','UNKNOWN')
           OR da.provider_message_id IS NOT NULL
      )::integer AS post_handoff_attempt_count,
      array_agg(da.state::text ORDER BY da.attempt_number) AS attempt_states,
      (array_agg(da.state::text ORDER BY da.attempt_number DESC))[1] AS latest_attempt_state,
      (array_agg(da.error_class ORDER BY da.attempt_number DESC))[1] AS latest_error_class,
      (array_agg(da.provider_message_id ORDER BY da.attempt_number DESC))[1] AS latest_provider_message_id
    FROM henvalt.delivery_attempts da
    WHERE da.tenant_id = r.tenant_id
      AND da.delivery_request_id = r.delivery_request_id
  ) a ON true
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS measurement_count,
      coalesce(sum(eum.billable_units), 0) AS measured_units
    FROM henvalt.email_usage_measurements eum
    JOIN henvalt.delivery_attempts da
      ON da.id = eum.delivery_attempt_id
     AND da.tenant_id = eum.tenant_id
    WHERE da.tenant_id = r.tenant_id
      AND da.delivery_request_id = r.delivery_request_id
  ) m ON true
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS provider_event_count,
      count(*) FILTER (
        WHERE pe.event_type IN (
          'activity.sent','activity.delivered','activity.hard_bounced',
          'activity.soft_bounced','activity.opened','activity.clicked'
        )
      )::integer AS post_handoff_event_count,
      array_agg(pe.event_type ORDER BY pe.occurred_at) AS provider_event_types,
      max(pe.occurred_at) AS latest_provider_event_at
    FROM henvalt.provider_events pe
    WHERE pe.tenant_id = r.tenant_id
      AND pe.delivery_request_id = r.delivery_request_id
      AND pe.provider = 'mailersend'
      AND pe.processed_at IS NOT NULL
  ) p ON true
)
SELECT
  tenant_id,
  delivery_request_id,
  reservation_state,
  CASE
    WHEN measurement_count > 0
      OR post_handoff_attempt_count > 0
      OR post_handoff_event_count > 0
      THEN 'CONSUMED_EVIDENCE_REVIEW'
    WHEN provider_claimed_at IS NOT NULL
      OR attempt_count > 0
      THEN 'AMBIGUOUS_HANDOFF_HOLD'
    ELSE 'NO_ACCEPTANCE_EVIDENCE_HOLD'
  END AS reconciliation_class,
  'HOLD_NO_AUTOMATIC_RELEASE' AS required_action,
  false AS automatic_release_permitted
FROM reservation_evidence
WHERE reservation_state = 'RESERVED'
  AND reserved_at < now() - interval '5 minutes';

DO $assert_report$
DECLARE
  v_count integer;
BEGIN
  SELECT count(*) INTO v_count FROM reconciliation_report_test;
  IF v_count <> 3 THEN
    RAISE EXCEPTION 'ASSERT_REPORT_ROW_COUNT expected=3 actual=%',v_count;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM reconciliation_report_test
     WHERE delivery_request_id='10000000-0000-0000-0000-000000000001'
       AND reconciliation_class='CONSUMED_EVIDENCE_REVIEW'
  ) THEN RAISE EXCEPTION 'ASSERT_REPORT_POSITIVE_EVIDENCE_CLASSIFICATION'; END IF;

  IF NOT EXISTS (
    SELECT 1 FROM reconciliation_report_test
     WHERE delivery_request_id='10000000-0000-0000-0000-000000000002'
       AND reconciliation_class='AMBIGUOUS_HANDOFF_HOLD'
  ) THEN RAISE EXCEPTION 'ASSERT_REPORT_AMBIGUOUS_HANDOFF_CLASSIFICATION'; END IF;

  IF NOT EXISTS (
    SELECT 1 FROM reconciliation_report_test
     WHERE delivery_request_id='10000000-0000-0000-0000-000000000003'
       AND reconciliation_class='NO_ACCEPTANCE_EVIDENCE_HOLD'
  ) THEN RAISE EXCEPTION 'ASSERT_REPORT_NO_EVIDENCE_HOLD_CLASSIFICATION'; END IF;

  IF EXISTS (
    SELECT 1 FROM reconciliation_report_test
     WHERE required_action <> 'HOLD_NO_AUTOMATIC_RELEASE'
        OR automatic_release_permitted IS DISTINCT FROM false
  ) THEN RAISE EXCEPTION 'ASSERT_REPORT_NEVER_AUTOMATICALLY_RELEASES'; END IF;
END;
$assert_report$;

SELECT reconciliation_class, count(*) AS rows
FROM reconciliation_report_test
GROUP BY reconciliation_class
ORDER BY reconciliation_class;
