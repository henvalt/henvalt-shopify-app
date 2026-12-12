-- Candidate-only monthly email reservation integration and lock-order fix.
-- The production-lineage migration 20261207140000 already defines the
-- reservation table, atomic slot RPC, monthly entitlement count, and
-- RESERVED/CONSUMED/RELEASED lifecycle. This migration extends that same design
-- to v2 final egress and makes usage-measurement writes take its reservation
-- lock instead of upgrading the shared tenant eligibility lock.

BEGIN;

-- billing_accounts remains directly mutable by service_role in the production
-- schema. A direct status/cap/activation update must not bypass the tenant
-- eligibility lock while a provider handoff is in flight.
CREATE OR REPLACE FUNCTION henvalt.guard_billing_account_mailersend_egress()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    PERFORM henvalt.lock_tenant_mailersend_egress(OLD.tenant_id);
    RETURN OLD;
  ELSIF TG_OP='UPDATE' THEN
    IF OLD.tenant_id IS DISTINCT FROM NEW.tenant_id THEN
      IF OLD.tenant_id < NEW.tenant_id THEN
        PERFORM henvalt.lock_tenant_mailersend_egress(OLD.tenant_id);
        PERFORM henvalt.lock_tenant_mailersend_egress(NEW.tenant_id);
      ELSE
        PERFORM henvalt.lock_tenant_mailersend_egress(NEW.tenant_id);
        PERFORM henvalt.lock_tenant_mailersend_egress(OLD.tenant_id);
      END IF;
    ELSE
      PERFORM henvalt.lock_tenant_mailersend_egress(NEW.tenant_id);
    END IF;
    RETURN NEW;
  ELSE
    PERFORM henvalt.lock_tenant_mailersend_egress(NEW.tenant_id);
    RETURN NEW;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_billing_account_mailersend_egress()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS billing_accounts_mailersend_egress_lock
  ON henvalt.billing_accounts;
CREATE TRIGGER billing_accounts_mailersend_egress_lock
BEFORE INSERT OR UPDATE OR DELETE ON henvalt.billing_accounts
FOR EACH ROW
EXECUTE FUNCTION henvalt.guard_billing_account_mailersend_egress();

-- Usage measurement writes serialize with reservation decisions on the same
-- tenant reservation key. Taking the exclusive tenant eligibility key here
-- would attempt a shared -> exclusive lock upgrade from v2's final-egress
-- transaction, which already holds the shared tenant key.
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
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        'henvalt:mailer-send-usage-reservation:' || OLD.tenant_id::text, 0
      )
    );
    RETURN OLD;
  ELSIF TG_OP='UPDATE' THEN
    v_old_tenant_id := OLD.tenant_id;
    v_new_tenant_id := NEW.tenant_id;
    IF v_old_tenant_id IS DISTINCT FROM v_new_tenant_id THEN
      IF v_old_tenant_id IS NULL THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text, 0
          )
        );
      ELSIF v_new_tenant_id IS NULL THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text, 0
          )
        );
      ELSIF v_old_tenant_id < v_new_tenant_id THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text, 0
          )
        );
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text, 0
          )
        );
      ELSE
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text, 0
          )
        );
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text, 0
          )
        );
      END IF;
    ELSE
      PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
          'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text, 0
        )
      );
    END IF;
    RETURN NEW;
  ELSE
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        'henvalt:mailer-send-usage-reservation:' || NEW.tenant_id::text, 0
      )
    );
    RETURN NEW;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_tenant_mailersend_egress()
  FROM PUBLIC, anon, authenticated;

-- Attempt usage is written by the SECURITY DEFINER record_delivery_result RPC,
-- whose patched body acquires the tenant eligibility + reservation locks before
-- inserting an attempt. Do not allow service_role or API roles to bypass that
-- serialization with direct delivery_attempts DML.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE henvalt.delivery_attempts
  FROM PUBLIC, anon, authenticated, service_role;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_anchor text;
  v_replacement text;
BEGIN
  -- A NULL activation timestamp must use the stable billing-account creation
  -- timestamp. A month-start fallback combined with 30-day stepping can move
  -- the window forward at a month boundary and drop a one-day-old reservation.
  v_oid := to_regprocedure('henvalt.assert_mailersend_delivery_entitlement(uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_ENTITLEMENT_ASSERTION_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_anchor := 'COALESCE(v_account.activated_at, now())';
  v_replacement := 'COALESCE(v_account.activated_at, v_account.created_at)';
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_BILLING_CYCLE_STABLE_ANCHOR_PATCH_FAILED';
  END IF;
  EXECUTE v_patched;

  -- The legacy v1 reservation RPC is called before its one-shot delivery claim
  -- and accepts UNKNOWN/unclaimed requests. V2 calls it after claim and accepts
  -- only the PENDING/current-attempt shape already validated by the v2 fence.
  v_oid := to_regprocedure('henvalt.reserve_mailersend_email_usage_slot(uuid,uuid)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_anchor := $anchor$       AND dr.status = 'UNKNOWN'
       AND dr.channel = 'EMAIL'
       AND lower(COALESCE(dr.provider, '')) = 'mailersend'
       AND dr.provider_claimed_at IS NULL$anchor$;
  v_replacement := $replacement$       AND (
         (dr.status = 'UNKNOWN' AND dr.provider_claimed_at IS NULL)
         OR (
           dr.status = 'PENDING'
           AND dr.provider_claimed_at IS NOT NULL
           AND dr.current_attempt_id IS NOT NULL
           AND dr.provider_egress_started_at IS NULL
         )
       )
       AND dr.channel = 'EMAIL'
       AND lower(COALESCE(dr.provider, '')) = 'mailersend'$replacement$;
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_USAGE_RESERVATION_V2_CLAIM_SHAPE_PATCH_FAILED';
  END IF;
  EXECUTE v_patched;

  -- V2 must acquire the reservation mutex before retry/lifecycle row locks.
  -- The reservation RPC later re-enters this same transaction lock.
  v_oid := to_regprocedure(
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)'
  );
  IF v_oid IS NULL THEN RAISE EXCEPTION 'MAILERSEND_V2_FINAL_EGRESS_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position('henvalt:mailer-send-usage-reservation:' IN v_definition)>0 THEN
    RAISE EXCEPTION 'MAILERSEND_V2_USAGE_RESERVATION_LOCK_ALREADY_PRESENT';
  END IF;

  v_anchor := $anchor$  PERFORM henvalt.lock_customer_communication_identity(
    p_tenant_id,
    (SELECT dr.recipient_reference
       FROM henvalt.delivery_requests dr
      WHERE dr.id = p_delivery_request_id
        AND dr.tenant_id = p_tenant_id)
  );$anchor$;
  v_replacement := $replacement$  PERFORM henvalt.lock_customer_communication_identity(
    p_tenant_id,
    (SELECT dr.recipient_reference
       FROM henvalt.delivery_requests dr
      WHERE dr.id = p_delivery_request_id
        AND dr.tenant_id = p_tenant_id)
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      'henvalt:mailer-send-usage-reservation:' || p_tenant_id::text, 0
    )
  );$replacement$;
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_V2_USAGE_LOCK_ORDER_PATCH_FAILED';
  END IF;
  v_definition := v_patched;

  -- Reserve after the request/attempt/lease validation, but while the
  -- reservation mutex is already held and before the durable egress marker.
  v_anchor := '  v_marked := henvalt.mark_mailersend_provider_egress_started(';
  v_replacement := $replacement$  IF NOT henvalt.reserve_mailersend_email_usage_slot(
    p_tenant_id, p_delivery_request_id
  ) THEN
    RETURN false;
  END IF;

  v_marked := henvalt.mark_mailersend_provider_egress_started($replacement$;
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_V2_USAGE_RESERVATION_CALL_PATCH_FAILED';
  END IF;
  v_definition := v_patched;

  v_anchor := $anchor$  IF v_marked IS DISTINCT FROM true THEN
    RETURN false;
  END IF;$anchor$;
  v_replacement := $replacement$  IF v_marked IS DISTINCT FROM true THEN
    UPDATE henvalt.mailersend_email_usage_reservations
       SET state='RELEASED', updated_at=now()
     WHERE tenant_id=p_tenant_id
       AND delivery_request_id=p_delivery_request_id
       AND state='RESERVED';
    RETURN false;
  END IF;$replacement$;
  v_patched := replace(v_definition,v_anchor,v_replacement);
  IF v_patched=v_definition THEN
    RAISE EXCEPTION 'MAILERSEND_V2_USAGE_RESERVATION_RELEASE_PATCH_FAILED';
  END IF;
  EXECUTE v_patched;
END;
$patch$;

COMMIT;
