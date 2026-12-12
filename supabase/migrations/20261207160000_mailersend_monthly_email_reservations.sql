-- Candidate-only lock-order correction for monthly email usage reservations.
-- The production-lineage migration 20261207140000 already creates the
-- mailersend_email_usage_reservations table, atomic reservation RPC, monthly
-- entitlement check, and result-state transitions (RESERVED/CONSUMED/RELEASED).
--
-- Its reservation RPC serializes slot decisions on the tenant-specific
-- mailer-send-usage-reservation advisory key. Usage-measurement writes must use
-- that same key. They must NOT take the exclusive tenant eligibility key:
-- v2 final egress holds a shared tenant eligibility lock while its attempt
-- trigger writes email_usage_measurements, and upgrading shared -> exclusive
-- can deadlock concurrent sends.
--
-- This migration deliberately does not create a second reservation schema or
-- replace the established reservation lifecycle.

BEGIN;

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
        'henvalt:mailer-send-usage-reservation:' || OLD.tenant_id::text,
        0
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
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text,
            0
          )
        );
      ELSIF v_new_tenant_id IS NULL THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text,
            0
          )
        );
      ELSIF v_old_tenant_id < v_new_tenant_id THEN
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text,
            0
          )
        );
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text,
            0
          )
        );
      ELSE
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text,
            0
          )
        );
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            'henvalt:mailer-send-usage-reservation:' || v_old_tenant_id::text,
            0
          )
        );
      END IF;
    ELSE
      PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
          'henvalt:mailer-send-usage-reservation:' || v_new_tenant_id::text,
          0
        )
      );
    END IF;
    RETURN NEW;
  ELSE
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        'henvalt:mailer-send-usage-reservation:' || NEW.tenant_id::text,
        0
      )
    );
    RETURN NEW;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.guard_tenant_mailersend_egress()
  FROM PUBLIC, anon, authenticated;

COMMIT;
