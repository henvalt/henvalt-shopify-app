\set ON_ERROR_STOP on

DO $acceptance$
DECLARE
  v_id uuid;
  v_role text;
  v_events integer;
  v_status record;
  v_token text;
  v_secret_reads bigint;
  v_test_message uuid;
  v_test_tenant uuid;
  v_test_request uuid;
BEGIN
  IF henvalt.provider_sending_is_enabled() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'default interlock is not closed';
  END IF;

  SELECT * INTO v_status FROM henvalt.provider_sending_status();
  IF v_status.enabled IS DISTINCT FROM false
     OR v_status.control_present IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'non-secret status surface did not report default-deny state: %', v_status;
  END IF;
  IF position('FOR SHARE' in pg_get_functiondef('henvalt.assert_provider_sending_enabled()'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'provider send assertion does not serialize against operator stop';
  END IF;
  IF NOT has_function_privilege('service_role', 'henvalt.get_mailersend_token_for_delivery(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'henvalt.get_mailersend_token_for_delivery(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'henvalt.get_mailersend_token_for_delivery(uuid,uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'credential-release wrapper or private legacy implementation has incorrect grants';
  END IF;
  IF NOT has_function_privilege('service_role', 'henvalt.provider_sending_status()', 'EXECUTE')
     OR has_function_privilege('anon', 'henvalt.provider_sending_status()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'henvalt.provider_sending_status()', 'EXECUTE') THEN
    RAISE EXCEPTION 'provider status surface has incorrect execute grants';
  END IF;

  FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_table_privilege(v_role, 'henvalt.provider_send_control', 'SELECT')
       OR has_table_privilege(v_role, 'henvalt.provider_send_control', 'UPDATE')
       OR has_table_privilege(v_role, 'henvalt.provider_send_control_events', 'SELECT')
       OR has_table_privilege(v_role, 'henvalt.provider_send_control_events', 'INSERT')
       OR has_function_privilege(v_role, 'henvalt.provider_sending_is_enabled()', 'EXECUTE')
       OR has_function_privilege(v_role, 'henvalt.assert_provider_sending_enabled()', 'EXECUTE')
       OR has_function_privilege(v_role, 'henvalt.set_provider_sending_enabled(boolean,text)', 'EXECUTE')
       OR has_function_privilege(v_role, 'henvalt.enforce_provider_send_interlock()', 'EXECUTE') THEN
      RAISE EXCEPTION 'application role % has unexpected interlock privileges', v_role;
    END IF;
  END LOOP;

  BEGIN
    INSERT INTO henvalt.delivery_requests(status) VALUES ('UNKNOWN');
    RAISE EXCEPTION 'expected direct UNKNOWN insert to be blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;

  INSERT INTO henvalt.delivery_requests(status) VALUES ('PENDING') RETURNING id INTO v_id;
  BEGIN
    UPDATE henvalt.delivery_requests SET status = 'UNKNOWN' WHERE id = v_id;
    RAISE EXCEPTION 'expected PENDING to UNKNOWN transition to be blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;

  BEGIN
    UPDATE henvalt.delivery_requests SET provider_claimed_at = now() WHERE id = v_id;
    RAISE EXCEPTION 'expected provider credential claim to be blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;

  INSERT INTO vault.decrypted_secrets(id, name, decrypted_secret)
  VALUES (gen_random_uuid(), 'synthetic-mailersend-token', 'synthetic-mailersend-token-value');

  -- Give the synthetic normal-delivery request a real tenant-matched stored
  -- message so the new envelope-reference guard can be exercised positively.
  INSERT INTO henvalt.messages(tenant_id, metadata)
  VALUES (gen_random_uuid(), '{}'::jsonb)
  RETURNING id, tenant_id INTO v_test_message, v_test_tenant;
  UPDATE henvalt.delivery_requests
     SET tenant_id = v_test_tenant,
         message_reference = v_test_message
   WHERE id = v_id;

  -- Prepare a request while the gate is open, then close it before the
  -- credential-release RPC. The wrapper must deny before its private legacy
  -- implementation can claim the row or reach the Vault read.
  PERFORM henvalt.set_provider_sending_enabled(true, 'prepare synthetic credential-release fixture');
  UPDATE henvalt.delivery_requests SET status = 'UNKNOWN' WHERE id = v_id;
  PERFORM henvalt.set_provider_sending_enabled(false, 'close before synthetic credential-release attempt');
  BEGIN
    PERFORM henvalt.get_mailersend_token_for_delivery(v_test_tenant, v_id);
    RAISE EXCEPTION 'expected credential release to be blocked while closed';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;
  SELECT last_value INTO v_secret_reads FROM henvalt.mailersend_secret_read_counter;
  IF (SELECT is_called FROM henvalt.mailersend_secret_read_counter) IS TRUE THEN
    RAISE EXCEPTION 'Vault read was reached while provider sending was disabled';
  END IF;

  PERFORM henvalt.set_provider_sending_enabled(true, 'synthetic PostgreSQL staging integration test');
  v_token := henvalt.get_mailersend_token_for_delivery(gen_random_uuid(), v_id);
  IF v_token IS DISTINCT FROM 'synthetic-mailersend-token-value' THEN
    RAISE EXCEPTION 'enabled credential-release wrapper did not return the synthetic test token';
  END IF;
  IF (SELECT is_called FROM henvalt.mailersend_secret_read_counter) IS NOT TRUE THEN
    RAISE EXCEPTION 'enabled credential-release wrapper did not reach synthetic Vault fixture';
  END IF;
  SELECT last_value INTO v_secret_reads FROM henvalt.mailersend_secret_read_counter;

  -- The legacy manual one-off test route remains denied even when the global
  -- gate is open for normal, otherwise-eligible recovery delivery.
  INSERT INTO henvalt.messages(tenant_id, metadata)
  VALUES (gen_random_uuid(), '{"test_only":"true"}'::jsonb)
  RETURNING id, tenant_id INTO v_test_message, v_test_tenant;
  INSERT INTO henvalt.delivery_requests(tenant_id, message_reference, status)
  VALUES (v_test_tenant, v_test_message, 'UNKNOWN')
  RETURNING id INTO v_test_request;
  BEGIN
    PERFORM henvalt.get_mailersend_token_for_delivery(v_test_tenant, v_test_request);
    RAISE EXCEPTION 'legacy one-off test route was not blocked';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_ONE_OFF_TEST_SEND_DISABLED' THEN RAISE; END IF;
  END;
  IF (SELECT last_value FROM henvalt.mailersend_secret_read_counter) IS DISTINCT FROM v_secret_reads THEN
    RAISE EXCEPTION 'one-off test route reached the synthetic Vault read boundary';
  END IF;

  -- A NULL message_reference must not bypass the test-only/immutable-envelope
  -- check and reach the legacy credential reader.
  INSERT INTO henvalt.delivery_requests(tenant_id, message_reference, status)
  VALUES (gen_random_uuid(), NULL, 'UNKNOWN')
  RETURNING id, tenant_id INTO v_test_request, v_test_tenant;
  BEGIN
    PERFORM henvalt.get_mailersend_token_for_delivery(v_test_tenant, v_test_request);
    RAISE EXCEPTION 'NULL message_reference was allowed to release a provider credential';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_DELIVERY_MESSAGE_UNVERIFIED' THEN RAISE; END IF;
  END;
  IF (SELECT last_value FROM henvalt.mailersend_secret_read_counter) IS DISTINCT FROM v_secret_reads THEN
    RAISE EXCEPTION 'NULL message_reference reached the synthetic Vault read boundary';
  END IF;

  PERFORM henvalt.set_provider_sending_enabled(false, 'close after synthetic staging integration test');
  IF henvalt.provider_sending_is_enabled() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'interlock did not close after operator change';
  END IF;

  BEGIN
    UPDATE henvalt.delivery_requests SET status = 'UNKNOWN' WHERE id = v_id;
    RAISE EXCEPTION 'expected already-UNKNOWN update to be blocked after close';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;

  -- The row already has a provider_claimed_at lease after the successful
  -- credential-release test above. The fresh NULL -> timestamp transition is
  -- tested earlier; re-writing an existing claim timestamp is not a new send.

  DELETE FROM henvalt.provider_send_control WHERE control_key = 'global';
  IF henvalt.provider_sending_is_enabled() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'missing control row did not fail closed';
  END IF;
  BEGIN
    PERFORM henvalt.get_mailersend_token_for_delivery(gen_random_uuid(), v_id);
    RAISE EXCEPTION 'missing control row allowed credential release';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM <> 'HENVALT_PROVIDER_SENDING_DISABLED' THEN RAISE; END IF;
  END;
  IF (SELECT last_value FROM henvalt.mailersend_secret_read_counter) IS DISTINCT FROM v_secret_reads THEN
    RAISE EXCEPTION 'missing control row reached the synthetic Vault read boundary';
  END IF;

  SELECT * INTO v_status FROM henvalt.provider_sending_status();
  IF v_status.enabled IS DISTINCT FROM false
     OR v_status.control_present IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'missing control row did not appear closed in status surface: %', v_status;
  END IF;

  BEGIN
    UPDATE henvalt.provider_send_control_events
       SET change_reason = 'tamper attempt';
    RAISE EXCEPTION 'expected audit update to be blocked';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
  BEGIN
    DELETE FROM henvalt.provider_send_control_events;
    RAISE EXCEPTION 'expected audit delete to be blocked';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  SELECT count(*) INTO v_events FROM henvalt.provider_send_control_events;
  IF v_events <> 4 THEN
    RAISE EXCEPTION 'append-only audit log changed unexpectedly, expected 4 events, got %', v_events;
  END IF;
END
$acceptance$;

SELECT 'provider-send interlock PostgreSQL acceptance passed' AS result;


SELECT 'provider-send interlock PostgreSQL acceptance passed' AS result;
