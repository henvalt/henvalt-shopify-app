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

-- Prove the postgres-owned v2 entry points can still invoke the revoked
-- helpers internally after direct service_role EXECUTE has been removed.
UPDATE henvalt.recovery_interventions
   SET status='SENDING', sent_at=NULL, delivered_at=NULL, updated_at=clock_timestamp()
 WHERE id='99999999-9999-4999-8999-999999999999';

INSERT INTO henvalt.delivery_requests(
  id,tenant_id,intervention_id,recovery_id,opportunity_id,channel,
  recipient_reference,idempotency_key,status,provider,delivery_mode,
  message_reference,shopify_connection_id
) VALUES (
  '90909090-9090-4090-8090-909090909090',
  '11111111-1111-4111-8111-111111111111',
  '99999999-9999-4999-8999-999999999999',
  'ffffffff-ffff-4fff-8fff-ffffffffffff',
  'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
  'EMAIL','buyer@example.test','legacy-helper-nested-call-test','PENDING',
  'mailersend','HENVALT_MANAGED',
  '13131313-1313-4313-8313-131313131313',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
);

DO $nested$
DECLARE
  v_auth jsonb;
  v_claim jsonb;
  v_begun boolean;
  v_req henvalt.delivery_requests%ROWTYPE;
BEGIN
  v_auth := henvalt.authorize_delivery_request(
    '11111111-1111-4111-8111-111111111111',
    '90909090-9090-4090-8090-909090909090',
    '99999999-9999-4999-8999-999999999999',
    'ffffffff-ffff-4fff-8fff-ffffffffffff',
    'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
    'buyer@example.test',
    'legacy-helper-nested-call-test'
  );
  IF COALESCE((v_auth->>'can_send')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Nested helper fixture authorization failed: %',v_auth;
  END IF;

  v_claim := henvalt.claim_mailersend_delivery_v2(
    '11111111-1111-4111-8111-111111111111',
    '90909090-9090-4090-8090-909090909090',
    'edge-test-after-legacy-revoke',
    120
  );
  IF v_claim->>'provider_token' <> 'synthetic-mailersend-token'
     OR NULLIF(v_claim->>'attempt_id','') IS NULL THEN
    RAISE EXCEPTION 'Fenced claim could not call internal token helper after revoke';
  END IF;

  v_begun := henvalt.begin_mailersend_delivery_egress_v2(
    '11111111-1111-4111-8111-111111111111',
    '90909090-9090-4090-8090-909090909090',
    (v_claim->>'attempt_id')::uuid,
    v_claim->>'claim_token',
    (v_claim->>'fence_epoch')::bigint,
    NULL,NULL,NULL
  );
  IF v_begun IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Fenced egress could not call internal egress helper after revoke';
  END IF;

  SELECT * INTO v_req FROM henvalt.delivery_requests
   WHERE id='90909090-9090-4090-8090-909090909090';
  IF v_req.status <> 'UNKNOWN' OR v_req.provider_egress_started_at IS NULL THEN
    RAISE EXCEPTION 'Nested fenced egress did not persist the durable egress state';
  END IF;
END;
$nested$;
