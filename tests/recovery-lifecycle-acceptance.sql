CREATE FUNCTION fixture.expect_denied(p_id uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    PERFORM henvalt.create_recovery_sequence(p_id);
    RAISE EXCEPTION 'unexpected sequence authorization';
  EXCEPTION WHEN check_violation OR insufficient_privilege THEN
    NULL;
  END;
END $$;

DO $$
DECLARE a uuid; b uuid;
BEGIN
  -- Invalid conditions before the first recovery: real communication evaluator.
  UPDATE henvalt.opportunities SET customer_id=NULL WHERE id=fixture.id(51);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.opportunities SET customer_id=fixture.id(21),value_at_risk=0 WHERE id=fixture.id(51);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.opportunities SET value_at_risk='NaN' WHERE id=fixture.id(51);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.opportunities SET value_at_risk=100,expires_at=now()-interval '1 second' WHERE id=fixture.id(51);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.opportunities SET expires_at=now()+interval '1 day',source_event_id=fixture.id(42) WHERE id=fixture.id(51);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.opportunities SET source_event_id=fixture.id(41) WHERE id=fixture.id(51);
  UPDATE henvalt.customers SET email_consent=false WHERE id=fixture.id(21);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.customers SET email_consent=true,metadata=metadata||'{"email_marketing_consent_state":"unsubscribed"}' WHERE id=fixture.id(21);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.customers SET metadata=metadata||'{"email_marketing_consent_state":"subscribed"}' WHERE id=fixture.id(21);
  INSERT INTO henvalt.email_suppressions(tenant_id,customer_id,email_normalized,active) VALUES(fixture.id(1),fixture.id(21),'a@example.invalid',true);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.email_suppressions SET active=false;
  INSERT INTO henvalt.orders VALUES(fixture.id(61),fixture.id(1),fixture.id(11),fixture.id(31),NULL,'paid');
  PERFORM fixture.expect_denied(fixture.id(51));
  DELETE FROM henvalt.orders WHERE id=fixture.id(61);
  IF EXISTS(SELECT 1 FROM henvalt.recovery_sequences) THEN RAISE EXCEPTION 'denied sequence persisted'; END IF;

  a:=henvalt.create_recovery_sequence(fixture.id(51));
  IF a IS NULL OR henvalt.create_recovery_sequence(fixture.id(51)) IS DISTINCT FROM a THEN RAISE EXCEPTION 'sequence idempotency failed'; END IF;
  PERFORM fixture.expect_denied(fixture.id(52));
  b:=henvalt.create_recovery_sequence(fixture.id(53));
  IF a=b OR b IS NULL THEN RAISE EXCEPTION 'independent merchant sequence failed'; END IF;
  IF (SELECT count(*) FROM henvalt.recovery_sequences)<>2 THEN RAISE EXCEPTION 'unexpected sequence count'; END IF;

  UPDATE henvalt.customers SET email_consent=false WHERE id=fixture.id(21);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.customers SET email_consent=true WHERE id=fixture.id(21);
  UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(11);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
  UPDATE henvalt.tenants SET settings=jsonb_set(settings,'{henvalt_app,recoveryEnabled}','false') WHERE id=fixture.id(1);
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.tenants SET settings=jsonb_set(settings,'{henvalt_app,recoveryEnabled}','true') WHERE id=fixture.id(1);
  UPDATE henvalt.provider_send_control SET provider_sending_enabled=false;
  PERFORM fixture.expect_denied(fixture.id(51));
  UPDATE henvalt.provider_send_control SET provider_sending_enabled=true;
  IF has_function_privilege('anon','henvalt.create_recovery_sequence(uuid)','EXECUTE')
     OR has_function_privilege('authenticated','henvalt.create_recovery_sequence(uuid)','EXECUTE')
     OR NOT has_function_privilege('service_role','henvalt.create_recovery_sequence(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'sequence RPC grants invalid';
  END IF;
  RAISE NOTICE 'PASS recovery eligibility, duplicate sequence, two merchants and revocation';
END $$;
