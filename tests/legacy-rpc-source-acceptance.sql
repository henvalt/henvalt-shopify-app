DO $$
DECLARE
  expected record;
  actual pg_proc%ROWTYPE;
BEGIN
  FOR expected IN
    SELECT * FROM (VALUES
      ('upsert_customer','henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)','e7534f1c3bc38e6186ac4f06552441ae'),
      ('upsert_checkout','henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)','1807116bafb10c0565a3deaa623ba9a3'),
      ('create_opportunity_idempotent','henvalt.create_opportunity_idempotent(uuid,uuid,uuid,uuid,henvalt.opportunity_type,numeric,character,numeric,text,timestamp with time zone,uuid)','3e12b1704081522d7661b2a5dbacb2da'),
      ('get_recovery_flow_delay','henvalt.get_recovery_flow_delay(uuid,text)','cd5b455d51c58def518c965bfba09e5f'),
      ('defer_payment_webhook_reconciliation','henvalt.defer_payment_webhook_reconciliation(uuid,text)','ed7098471d438edeaf163d887be29d43'),
      ('reconcile_deferred_payment_webhooks','henvalt.reconcile_deferred_payment_webhooks(integer)','daa3924c89cfcf1035ce6744af57ef73')
    ) AS x(name,signature,digest)
  LOOP
    SELECT p.* INTO actual
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='henvalt' AND p.oid::regprocedure::text=expected.signature;
    IF NOT FOUND THEN RAISE EXCEPTION 'restored function missing: %',expected.name; END IF;
    IF md5(trim(pg_get_functiondef(actual.oid))) IS DISTINCT FROM expected.digest THEN
      RAISE EXCEPTION 'restored function body differs from live catalog: %',expected.name;
    END IF;
    IF actual.prosecdef IS DISTINCT FROM true OR pg_get_userbyid(actual.proowner) IS DISTINCT FROM 'postgres'
       OR actual.proconfig IS NULL OR NOT EXISTS(SELECT 1 FROM unnest(actual.proconfig) c WHERE c LIKE 'search_path=%') THEN
      RAISE EXCEPTION 'restored function execution context changed: %',expected.name;
    END IF;
    IF has_function_privilege('anon',actual.oid,'EXECUTE')
       OR has_function_privilege('authenticated',actual.oid,'EXECUTE')
       OR NOT has_function_privilege('service_role',actual.oid,'EXECUTE') THEN
      RAISE EXCEPTION 'restored function ACL changed: %',expected.name;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS six restored RPC definitions, hashes, owners, SECURITY DEFINER, pinned search_path and service_role-only execute ACL';
END $$;
