-- Acceptance checks for 20261206100000_retire_legacy_mailersend_rpcs.sql.
-- Run after applying the candidate migration in an isolated PostgreSQL 17 DB.

DO $test$
DECLARE
  v_name text;
  v_oid oid;
  v_legacy text[] := ARRAY[
    'henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)',
    'henvalt.mark_mailersend_provider_egress_started(uuid,uuid)',
    'henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)'
  ];
  v_v2 text[] := ARRAY[
    'henvalt.claim_mailersend_delivery_v2(uuid,uuid,text,integer)',
    'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)',
    'henvalt.record_mailersend_delivery_result_v2(uuid,uuid,uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)'
  ];
BEGIN
  FOREACH v_name IN ARRAY v_legacy LOOP
    v_oid := to_regprocedure(v_name);
    IF v_oid IS NULL THEN RAISE EXCEPTION 'LEGACY_RPC_MISSING: %', v_name; END IF;
    IF has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'SERVICE_ROLE_STILL_HAS_LEGACY_RPC: %', v_name;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
       OR EXISTS (
         SELECT 1
           FROM pg_proc p,
                LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
          WHERE p.oid = v_oid AND a.grantee = 0 AND a.privilege_type = 'EXECUTE'
       ) THEN
      RAISE EXCEPTION 'CLIENT_ROLE_HAS_LEGACY_RPC: %', v_name;
    END IF;
    IF NOT has_function_privilege('postgres', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'OWNER_CANNOT_INVOKE_INTERNAL_HELPER: %', v_name;
    END IF;
  END LOOP;

  FOREACH v_name IN ARRAY v_v2 LOOP
    v_oid := to_regprocedure(v_name);
    IF v_oid IS NULL THEN RAISE EXCEPTION 'V2_RPC_MISSING: %', v_name; END IF;
    IF NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'SERVICE_ROLE_CANNOT_INVOKE_V2_RPC: %', v_name;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
       OR EXISTS (
         SELECT 1
           FROM pg_proc p,
                LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
          WHERE p.oid = v_oid AND a.grantee = 0 AND a.privilege_type = 'EXECUTE'
       ) THEN
      RAISE EXCEPTION 'CLIENT_ROLE_HAS_V2_RPC: %', v_name;
    END IF;
  END LOOP;
END;
$test$;
