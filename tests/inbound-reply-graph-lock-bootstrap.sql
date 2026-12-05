\set ON_ERROR_STOP on
CREATE SCHEMA henvalt;
CREATE TABLE henvalt.customer_conversations(
  id uuid, tenant_id uuid, customer_id uuid, opportunity_id uuid, recovery_id uuid,
  reply_token_hash text, status text
);
CREATE TABLE henvalt.customers(id uuid, tenant_id uuid, email text);
CREATE TABLE henvalt.tenants(id uuid, status text);
CREATE TABLE henvalt.provider_events(id uuid);
CREATE OR REPLACE FUNCTION henvalt.lock_recovery_graph_for_mutation(uuid,uuid)
RETURNS void LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

CREATE FUNCTION henvalt.process_mailersend_inbound_reply(p_payload jsonb, p_raw_body_base64 text)
RETURNS jsonb LANGUAGE plpgsql AS $function$
DECLARE
  v_tenant uuid;
  v_customer uuid;
  v_conversation uuid;
  v_opportunity uuid;
  v_recovery uuid;
  v_sender text := 'customer@example.test';
BEGIN
  IF true THEN
    SELECT cc.tenant_id, cc.id, cc.customer_id, cc.opportunity_id, cc.recovery_id
      INTO v_tenant, v_conversation, v_customer, v_opportunity, v_recovery
    FROM henvalt.customer_conversations cc
    JOIN henvalt.customers c ON c.id = cc.customer_id AND c.tenant_id = cc.tenant_id
    JOIN henvalt.tenants t ON t.id = cc.tenant_id
    WHERE cc.reply_token_hash = 'fixture'
      AND cc.status NOT IN ('OPTED_OUT','CLOSED')
      AND t.status = 'ACTIVE'
      AND lower(c.email) = v_sender
    LIMIT 1;
  END IF;

  INSERT INTO henvalt.provider_events (id) VALUES (gen_random_uuid());
  RETURN '{}'::jsonb;
END;
$function$;
