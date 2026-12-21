DO $$
DECLARE
  expected record;
  actual pg_proc%ROWTYPE;
  checked_count integer := 0;
BEGIN
  FOR expected IN
    SELECT * FROM (VALUES
      ('upsert_customer','henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)','e7534f1c3bc38e6186ac4f06552441ae'),
      ('upsert_checkout','henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)','1807116bafb10c0565a3deaa623ba9a3'),
      ('create_opportunity_idempotent','henvalt.create_opportunity_idempotent(uuid,uuid,uuid,uuid,henvalt.opportunity_type,numeric,character,numeric,text,timestamp with time zone,uuid)','3e12b1704081522d7661b2a5dbacb2da'),
      ('get_recovery_flow_delay','henvalt.get_recovery_flow_delay(uuid,text)','cd5b455d51c58def518c965bfba09e5f'),
      ('defer_payment_webhook_reconciliation','henvalt.defer_payment_webhook_reconciliation(uuid,text)','ed7098471d438edeaf163d887be29d43'),
      ('create_intervention','henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid)','8a4ec3793c082d36b3f5408d2150d395'),
      ('enqueue_execute_intervention','henvalt.enqueue_execute_intervention(uuid)','dc42bacd67e5cfdc2c0593401c0cdccc'),
      ('create_intervention_and_enqueue','henvalt.create_intervention_and_enqueue(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid)','9a8d591eb9508ac7dd22142c8b5fc4a6'),
      ('create_recovery_sequence','henvalt.create_recovery_sequence(uuid)','fa5c5f5fc70f2a524cc18ffc5fa41031'),
      ('evaluate_communication_eligibility','henvalt.evaluate_communication_eligibility(uuid,uuid,text,text,jsonb)','5ffd29f175fca779d2900c5587aa6030'),
      ('evaluate_opportunity_communication_eligibility','henvalt.evaluate_opportunity_communication_eligibility(uuid,uuid)','2e1b3f1bdd4305805b2451f834ff35ed'),
      ('evaluate_eligibility','henvalt.evaluate_eligibility(uuid)','a69911887215d81729c93564f76574bd'),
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
    checked_count := checked_count + 1;
  END LOOP;
  IF checked_count <> 13 THEN RAISE EXCEPTION 'expected 13 restored RPCs, checked %',checked_count; END IF;
  RAISE NOTICE 'PASS % restored RPC definitions, hashes, owners, SECURITY DEFINER, pinned search_path and service_role-only execute ACL', checked_count;
END $$;
