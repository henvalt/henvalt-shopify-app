-- Candidate-only atomic reservation for the monthly MailerSend email ceiling.
-- A reservation is created in the same transaction that releases the provider
-- credential (legacy v1) or authorizes final egress (v2). It counts against the
-- ceiling while HTTP is in flight. Once the existing attempt measurement is
-- written, the reservation is marked CONSUMED and the measurement replaces it
-- in the count. An ambiguous attempt with no measurement remains reserved,
-- conservatively consuming capacity until manually reconciled.
--
-- This migration is intentionally additive and must be validated against the
-- production-shaped disposable fixture before any live migration proposal.

BEGIN;

CREATE TABLE henvalt.mailersend_email_usage_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL,
  delivery_request_id uuid NOT NULL REFERENCES henvalt.delivery_requests(id) ON DELETE CASCADE,
  cycle_start timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'RESERVED'
    CHECK (status IN ('RESERVED','CONSUMED')),
  reserved_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT mailersend_email_usage_reservations_request_unique
    UNIQUE (tenant_id, delivery_request_id)
);

CREATE INDEX mailersend_email_usage_reservations_active_cycle_idx
  ON henvalt.mailersend_email_usage_reservations(tenant_id, cycle_start)
  WHERE status='RESERVED';

-- Usage-measurement writes must serialize with slot reservations using the
-- billing-account row, not an exclusive tenant advisory lock. V2 final-egress
-- holds a shared tenant lock while its attempt-state trigger writes the usage
-- measurement; upgrading that shared lock to exclusive can deadlock concurrent
-- sends. The billing row is already the short atomic reservation mutex.
CREATE OR REPLACE FUNCTION henvalt.guard_tenant_mailersend_egress()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_old_tenant_id uuid;
  v_new_tenant_id uuid;
BEGIN
  IF TG_OP='DELETE' THEN
    PERFORM 1 FROM henvalt.billing_accounts
     WHERE tenant_id=OLD.tenant_id
     FOR UPDATE;
    RETURN OLD;
  ELSIF TG_OP='UPDATE' THEN
    v_old_tenant_id := OLD.tenant_id;
    v_new_tenant_id := NEW.tenant_id;
    IF v_old_tenant_id IS DISTINCT FROM v_new_tenant_id THEN
      IF v_old_tenant_id IS NULL THEN
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_new_tenant_id FOR UPDATE;
      ELSIF v_new_tenant_id IS NULL THEN
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_old_tenant_id FOR UPDATE;
      ELSIF v_old_tenant_id < v_new_tenant_id THEN
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_old_tenant_id FOR UPDATE;
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_new_tenant_id FOR UPDATE;
      ELSE
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_new_tenant_id FOR UPDATE;
        PERFORM 1 FROM henvalt.billing_accounts
         WHERE tenant_id=v_old_tenant_id FOR UPDATE;
      END IF;
    ELSE
      PERFORM 1 FROM henvalt.billing_accounts
       WHERE tenant_id=v_new_tenant_id FOR UPDATE;
    END IF;
    RETURN NEW;
  ELSE
    PERFORM 1 FROM henvalt.billing_accounts
     WHERE tenant_id=NEW.tenant_id
     FOR UPDATE;
    RETURN NEW;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_tenant_mailersend_egress()
  FROM PUBLIC, anon, authenticated;

ALTER TABLE henvalt.mailersend_email_usage_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE henvalt.mailersend_email_usage_reservations
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION henvalt.reserve_mailersend_email_usage_slot(
  p_tenant_id uuid,
  p_delivery_request_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_account henvalt.billing_accounts%ROWTYPE;
  v_cycle_start timestamptz;
  v_existing henvalt.mailersend_email_usage_reservations%ROWTYPE;
BEGIN
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_IDENTITY_REQUIRED'
      USING ERRCODE='22023';
  END IF;

  -- Never reserve capacity for a request outside this tenant or a non-MailerSend
  -- channel. The caller already owns the recipient/lifecycle lock boundary.
  PERFORM 1
    FROM henvalt.delivery_requests dr
   WHERE dr.id=p_delivery_request_id
     AND dr.tenant_id=p_tenant_id
     AND dr.channel='EMAIL'
     AND lower(COALESCE(dr.provider,''))='mailersend'
   FOR SHARE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  -- The billing-account row is a short critical section. It serializes only
  -- slot reservation decisions; the shared advisory tenant lock remains
  -- compatible across concurrent provider handoffs.
  SELECT *
    INTO v_account
    FROM henvalt.billing_accounts
   WHERE tenant_id=p_tenant_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  v_cycle_start := COALESCE(v_account.activated_at, now())
    + floor(greatest(
        0,
        extract(epoch FROM (
          now() - COALESCE(v_account.activated_at, now())
        )) / 2592000
      )) * interval '30 days';

  SELECT *
    INTO v_existing
    FROM henvalt.mailersend_email_usage_reservations
   WHERE tenant_id=p_tenant_id
     AND delivery_request_id=p_delivery_request_id
   FOR UPDATE;

  IF FOUND THEN
    RETURN v_existing.cycle_start=v_cycle_start
      AND v_existing.status IN ('RESERVED','CONSUMED');
  END IF;

  BEGIN
    PERFORM henvalt.assert_mailersend_delivery_entitlement(p_tenant_id);
  EXCEPTION WHEN insufficient_privilege THEN
    RETURN false;
  END;

  INSERT INTO henvalt.mailersend_email_usage_reservations(
    tenant_id,delivery_request_id,cycle_start,status
  ) VALUES (
    p_tenant_id,p_delivery_request_id,v_cycle_start,'RESERVED'
  );

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)
  TO service_role;

-- Convert a reservation into a measured usage row exactly once. The attempt
-- measurement and reservation state change share the same transaction.
CREATE OR REPLACE FUNCTION henvalt.consume_mailersend_email_usage_reservation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  UPDATE henvalt.mailersend_email_usage_reservations r
     SET status='CONSUMED',
         updated_at=clock_timestamp()
    FROM henvalt.delivery_attempts a
   WHERE a.id=NEW.delivery_attempt_id
     AND a.tenant_id=NEW.tenant_id
     AND r.tenant_id=NEW.tenant_id
     AND r.delivery_request_id=a.delivery_request_id
     AND r.status='RESERVED';

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.consume_mailersend_email_usage_reservation()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS mailersend_consume_usage_reservation
  ON henvalt.email_usage_measurements;
CREATE TRIGGER mailersend_consume_usage_reservation
AFTER INSERT ON henvalt.email_usage_measurements
FOR EACH ROW
EXECUTE FUNCTION henvalt.consume_mailersend_email_usage_reservation();

-- Include in-flight reservations alongside persisted usage measurements.
CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_entitlement(
  p_tenant_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_account henvalt.billing_accounts%ROWTYPE;
  v_cycle_start timestamptz;
  v_measured_fee numeric(18,2) := 0;
  v_email_count integer := 0;
BEGIN
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'MAILERSEND_BILLING_TENANT_REQUIRED'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
    INTO v_account
    FROM henvalt.billing_accounts
   WHERE tenant_id = p_tenant_id;

  IF NOT FOUND OR NOT (
    v_account.status = 'ACTIVE'
    OR (v_account.status = 'PENDING' AND v_account.test_mode IS TRUE)
  ) THEN
    RAISE EXCEPTION 'HENVALT billing entitlement is not active; delivery denied'
      USING ERRCODE = '42501';
  END IF;

  v_cycle_start := COALESCE(v_account.activated_at, now())
    + floor(greatest(
        0,
        extract(epoch FROM (
          now() - COALESCE(v_account.activated_at, now())
        )) / 2592000
      )) * interval '30 days';

  SELECT COALESCE(sum(bm.henvalt_fee), 0)
    INTO v_measured_fee
    FROM henvalt.billing_measurements bm
   WHERE bm.tenant_id = p_tenant_id
     AND bm.currency = v_account.currency
     AND bm.created_at >= v_cycle_start
     AND bm.created_at < v_cycle_start + interval '30 days'
     AND bm.status IN ('MEASURED', 'BILLED');

  IF v_measured_fee >= v_account.usage_cap_amount THEN
    RAISE EXCEPTION 'HENVALT usage cap reached; delivery denied until the next billing interval'
      USING ERRCODE = '42501';
  END IF;

  SELECT
    (SELECT count(*) FROM henvalt.email_usage_measurements eum
      WHERE eum.tenant_id=p_tenant_id
        AND eum.created_at >= v_cycle_start
        AND eum.created_at < v_cycle_start + interval '30 days')
    +
    (SELECT count(*) FROM henvalt.mailersend_email_usage_reservations r
      WHERE r.tenant_id=p_tenant_id
        AND r.cycle_start=v_cycle_start
        AND r.status='RESERVED')
    INTO v_email_count;

  IF v_email_count >= v_account.monthly_email_limit THEN
    RAISE EXCEPTION 'HENVALT email usage limit reached; delivery denied until the next billing interval'
      USING ERRCODE = '42501';
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.assert_mailersend_delivery_entitlement(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.assert_mailersend_delivery_entitlement(uuid)
  TO service_role;

-- Replace the earlier check-only call in the production legacy token RPC with
-- one atomic slot reservation. The reservation and one-shot request claim are
-- in the same transaction; a failed claim rolls both back.
DO $legacy_patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_anchor text := 'PERFORM henvalt.assert_mailersend_delivery_entitlement(p_tenant_id);';
  v_replacement text := $replacement$
IF NOT henvalt.reserve_mailersend_email_usage_slot(
  p_tenant_id, p_delivery_request_id
) THEN
  RAISE EXCEPTION 'MAILERSEND_MONTHLY_EMAIL_LIMIT_REACHED'
    USING ERRCODE='42501';
END IF;
$replacement$;
BEGIN
  v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_LEGACY_TOKEN_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position('reserve_mailersend_email_usage_slot' IN v_definition)>0 THEN
    -- The production-lineage migration already contains the reservation call.
    -- Keep this migration compatible with that candidate baseline.
    NULL;
  ELSE
    v_patched := replace(v_definition,v_anchor,v_replacement);
    IF v_patched=v_definition THEN
      RAISE EXCEPTION 'MAILERSEND_LEGACY_TOKEN_RESERVATION_PATCH_ANCHOR_MISSING';
    END IF;
    EXECUTE v_patched;
  END IF;
END;
$legacy_patch$;

-- V2 final-egress path: reserve only after identity/lifecycle validation, just
-- before the durable egress marker. If the marker rejects, undo the reservation
-- in the same transaction so no slot is stranded by a denied attempt.
DO $v2_patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_anchor text := '  v_marked := henvalt.mark_mailersend_provider_egress_started(';
  v_replacement text := $replacement$  IF NOT henvalt.reserve_mailersend_email_usage_slot(
    p_tenant_id, p_delivery_request_id
  ) THEN
    RETURN false;
  END IF;

  v_marked := henvalt.mark_mailersend_provider_egress_started($replacement$;
  v_false_anchor text := $false_anchor$  IF v_marked IS DISTINCT FROM true THEN
    RETURN false;
  END IF;$false_anchor$;
  v_false_replacement text := $false_replacement$  IF v_marked IS DISTINCT FROM true THEN
    DELETE FROM henvalt.mailersend_email_usage_reservations
     WHERE tenant_id=p_tenant_id
       AND delivery_request_id=p_delivery_request_id
       AND status='RESERVED';
    RETURN false;
  END IF;$false_replacement$;
BEGIN
  v_oid := to_regprocedure(
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)'
  );
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_V2_FINAL_EGRESS_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position('reserve_mailersend_email_usage_slot' IN v_definition)>0 THEN
    RAISE EXCEPTION 'MAILERSEND_V2_RESERVATION_ALREADY_PRESENT_REVIEW_LINEAGE';
  END IF;
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_V2_RESERVATION_PATCH_ANCHOR_MISSING';
  END IF;
  v_definition := v_patched;
  v_patched := replace(v_definition,v_false_anchor,v_false_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_V2_RESERVATION_ROLLBACK_ANCHOR_MISSING';
  END IF;
  EXECUTE v_patched;
END;
$v2_patch$;

COMMIT;
