-- Retire direct service-role access to legacy MailerSend lifecycle RPCs.
--
-- The fenced v2 entry points still call the token and egress helpers internally.
-- Those nested calls execute as the SECURITY DEFINER owner (postgres); callers
-- must not invoke the helpers directly with the service_role credential.
-- The old result RPC is no longer part of the v2 lifecycle and is retired too.
--
-- Candidate only. Do not apply to production until active n8n workflow cutover
-- and the full migration/acceptance suite are verified.

BEGIN;

DO $guard$
DECLARE
  v_name text;
  v_oid oid;
  v_owner name;
  v_expected_owner name := 'postgres';
  v_required text[] := ARRAY[
    'henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)',
    'henvalt.mark_mailersend_provider_egress_started(uuid,uuid)',
    'henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)',
    'henvalt.claim_mailersend_delivery_v2(uuid,uuid,text,integer)',
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)'
  ];
BEGIN
  FOREACH v_name IN ARRAY v_required LOOP
    v_oid := to_regprocedure(v_name);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION 'LEGACY_RPC_RETIREMENT_PREREQUISITE_MISSING: %', v_name;
    END IF;

    SELECT r.rolname
      INTO v_owner
      FROM pg_proc p
      JOIN pg_roles r ON r.oid = p.proowner
     WHERE p.oid = v_oid;

    IF v_owner IS DISTINCT FROM v_expected_owner THEN
      RAISE EXCEPTION 'UNEXPECTED_RPC_OWNER: % owner=% expected=%',
        v_name, v_owner, v_expected_owner;
    END IF;

    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = v_oid) THEN
      RAISE EXCEPTION 'RPC_MUST_REMAIN_SECURITY_DEFINER: %', v_name;
    END IF;
  END LOOP;
END;
$guard$;

-- Internal helper calls remain valid from the postgres-owned v2 SECURITY
-- DEFINER functions. Direct service_role invocation is no longer permitted.
REVOKE ALL ON FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- The legacy result path has no attempt-id/fence-epoch contract. Only v2 result
-- reconciliation may be called by the delivery worker after cutover.
REVOKE ALL ON FUNCTION henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)
  FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid) IS
  'Internal helper only. Direct API execution revoked; invoked only inside the postgres-owned fenced claim RPC.';

COMMENT ON FUNCTION henvalt.mark_mailersend_provider_egress_started(uuid,uuid) IS
  'Internal helper only. Direct API execution revoked; invoked only inside the postgres-owned fenced egress RPC.';

COMMENT ON FUNCTION henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb) IS
  'Retired legacy result RPC. Direct execution revoked; use record_mailersend_delivery_result_v2 with the fenced attempt identity.';

COMMIT;
