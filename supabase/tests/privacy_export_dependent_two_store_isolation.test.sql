-- Expanded disposable two-store regression test for connection-scoped privacy export.
-- Apply candidate migrations 001, 002, and 004 first.
-- Two stores share a tenant AND customer email; all fixtures are synthetic.
-- Covers recovery, delivery, conversation, provider, token, webhook, and event chains.
-- Entire transaction rolls back.

begin;

do $test$
declare
  v_tenant uuid;
  v_conn_a uuid; v_conn_b uuid;
  v_customer_a uuid; v_customer_b uuid;
  v_checkout_a uuid; v_checkout_b uuid;
  v_session_a uuid; v_session_b uuid;
  v_order_a uuid; v_order_b uuid;
  v_opp_a uuid; v_opp_b uuid;
  v_sequence_a uuid; v_sequence_b uuid;
  v_intervention_a uuid; v_intervention_b uuid;
  v_delivery_a uuid; v_delivery_b uuid; v_delivery_b_mismatch uuid;
  v_attempt_a uuid; v_attempt_b uuid;
  v_provider_a uuid; v_provider_b uuid;
  v_conversation_a uuid; v_conversation_b uuid;
  v_conversation_message_a uuid; v_conversation_message_b uuid;
  v_message_a uuid; v_message_b uuid;
  v_tracking_a uuid; v_tracking_b uuid;
  v_unsubscribe_a uuid; v_unsubscribe_b uuid;
  v_webhook_a uuid; v_webhook_b uuid;
  v_event_a uuid; v_event_b uuid;
  v_suppression_id uuid;
  v_incident_id uuid;
  v_bad_intervention uuid; v_bad_delivery uuid; v_bad_conversation uuid;
  v_bad_order uuid; v_bad_opportunity uuid;
  v_unscoped_order uuid; v_unscoped_intervention uuid; v_bad_delivery_recovery uuid;
  v_shop_a text := 'expanded-a-' || gen_random_uuid()::text;
  v_shop_b text := 'expanded-b-' || gen_random_uuid()::text;
  v_domain_a text := 'expanded-a-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_domain_b text := 'expanded-b-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_customer_id_a text := 'expanded-customer-a-' || gen_random_uuid()::text;
  v_customer_id_b text := 'expanded-customer-b-' || gen_random_uuid()::text;
  v_email text := 'expanded-shared-' || gen_random_uuid()::text || '@example.invalid';
  v_result jsonb;
begin
  insert into henvalt.tenants(name)
  values ('Disposable expanded two-store export test')
  returning id into v_tenant;

  insert into henvalt.shopify_connections(tenant_id,shop_domain,shopify_shop_id)
  values (v_tenant,v_domain_a,v_shop_a) returning id into v_conn_a;
  insert into henvalt.shopify_connections(tenant_id,shop_domain,shopify_shop_id)
  values (v_tenant,v_domain_b,v_shop_b) returning id into v_conn_b;

  insert into henvalt.customers(tenant_id,shopify_connection_id,shopify_customer_id,email)
  values (v_tenant,v_conn_a,v_customer_id_a,v_email) returning id into v_customer_a;
  insert into henvalt.customers(tenant_id,shopify_connection_id,shopify_customer_id,email)
  values (v_tenant,v_conn_b,v_customer_id_b,v_email) returning id into v_customer_b;

  insert into henvalt.checkouts(tenant_id,shopify_connection_id,customer_id,shopify_checkout_id,email,total_value,currency,status)
  values (v_tenant,v_conn_a,v_customer_a,'checkout-a-'||gen_random_uuid()::text,v_email,10,'USD','OPEN')
  returning id into v_checkout_a;
  insert into henvalt.checkouts(tenant_id,shopify_connection_id,customer_id,shopify_checkout_id,email,total_value,currency,status)
  values (v_tenant,v_conn_b,v_customer_b,'checkout-b-'||gen_random_uuid()::text,v_email,20,'USD','OPEN')
  returning id into v_checkout_b;

  insert into henvalt.sessions(tenant_id,shopify_connection_id,customer_id,session_reference)
  values (v_tenant,v_conn_a,v_customer_a,'session-a-'||gen_random_uuid()::text)
  returning id into v_session_a;
  insert into henvalt.sessions(tenant_id,shopify_connection_id,customer_id,session_reference)
  values (v_tenant,v_conn_b,v_customer_b,'session-b-'||gen_random_uuid()::text)
  returning id into v_session_b;

  insert into henvalt.session_aliases(tenant_id,alias_reference,session_reference)
  values (v_tenant,'session-alias-a-'||gen_random_uuid()::text,
    (select session_reference from henvalt.sessions where id=v_session_a));

  insert into henvalt.orders(tenant_id,shopify_connection_id,customer_id,shopify_order_id,checkout_id,total_value,currency)
  values (v_tenant,v_conn_a,v_customer_a,'order-a-'||gen_random_uuid()::text,v_checkout_a,10,'USD')
  returning id into v_order_a;
  insert into henvalt.orders(tenant_id,shopify_connection_id,customer_id,shopify_order_id,checkout_id,total_value,currency)
  values (v_tenant,v_conn_b,v_customer_b,'order-b-'||gen_random_uuid()::text,v_checkout_b,20,'USD')
  returning id into v_order_b;

  insert into henvalt.opportunities(tenant_id,shopify_connection_id,customer_id,checkout_id,opportunity_type,value_at_risk,currency,idempotency_key)
  values (v_tenant,v_conn_a,v_customer_a,v_checkout_a,'ABANDONED_CHECKOUT',10,'USD','opp-a-'||gen_random_uuid()::text)
  returning id into v_opp_a;
  insert into henvalt.opportunities(tenant_id,shopify_connection_id,customer_id,checkout_id,opportunity_type,value_at_risk,currency,idempotency_key)
  values (v_tenant,v_conn_b,v_customer_b,v_checkout_b,'ABANDONED_CHECKOUT',20,'USD','opp-b-'||gen_random_uuid()::text)
  returning id into v_opp_b;

  insert into henvalt.recovery_sequences(tenant_id,shopify_connection_id,opportunity_id)
  values (v_tenant,v_conn_a,v_opp_a) returning id into v_sequence_a;
  insert into henvalt.recovery_sequences(tenant_id,shopify_connection_id,opportunity_id)
  values (v_tenant,v_conn_b,v_opp_b) returning id into v_sequence_b;

  insert into henvalt.recovery_interventions(tenant_id,shopify_connection_id,sequence_id,opportunity_id,channel,step_number,idempotency_key,recipient_reference)
  values (v_tenant,v_conn_a,v_sequence_a,v_opp_a,'EMAIL',1,'intervention-a-'||gen_random_uuid()::text,v_email)
  returning id into v_intervention_a;
  insert into henvalt.recovery_interventions(tenant_id,shopify_connection_id,sequence_id,opportunity_id,channel,step_number,idempotency_key,recipient_reference)
  values (v_tenant,v_conn_b,v_sequence_b,v_opp_b,'EMAIL',1,'intervention-b-'||gen_random_uuid()::text,v_email)
  returning id into v_intervention_b;

  insert into henvalt.delivery_requests(tenant_id,shopify_connection_id,intervention_id,channel,delivery_mode,recipient_reference,idempotency_key)
  values (v_tenant,v_conn_a,v_intervention_a,'EMAIL','HENVALT_MANAGED',v_email,'delivery-a-'||gen_random_uuid()::text)
  returning id into v_delivery_a;
  insert into henvalt.delivery_requests(tenant_id,shopify_connection_id,intervention_id,channel,delivery_mode,recipient_reference,idempotency_key)
  values (v_tenant,v_conn_b,v_intervention_b,'EMAIL','HENVALT_MANAGED',v_email,'delivery-b-'||gen_random_uuid()::text)
  returning id into v_delivery_b;

  insert into henvalt.delivery_requests(tenant_id,shopify_connection_id,intervention_id,channel,delivery_mode,recipient_reference,idempotency_key)
  values (v_tenant,v_conn_b,v_intervention_b,'EMAIL','HENVALT_MANAGED',v_email,'delivery-b-mismatch-'||gen_random_uuid()::text)
  returning id into v_delivery_b_mismatch;

  insert into henvalt.delivery_attempts(tenant_id,shopify_connection_id,delivery_request_id,attempt_number,state)
  values (v_tenant,v_conn_a,v_delivery_a,1,'PENDING') returning id into v_attempt_a;
  insert into henvalt.delivery_attempts(tenant_id,shopify_connection_id,delivery_request_id,attempt_number,state)
  values (v_tenant,v_conn_b,v_delivery_b,1,'PENDING') returning id into v_attempt_b;

  insert into henvalt.provider_events(provider,event_hash,event_type,recipient_email,tenant_id,delivery_request_id)
  values ('test-provider','provider-a-'||gen_random_uuid()::text,'delivered',v_email,v_tenant,v_delivery_a)
  returning id into v_provider_a;
  insert into henvalt.provider_events(provider,event_hash,event_type,recipient_email,tenant_id,delivery_request_id)
  values ('test-provider','provider-b-'||gen_random_uuid()::text,'delivered',v_email,v_tenant,v_delivery_b)
  returning id into v_provider_b;

  insert into henvalt.customer_conversations(tenant_id,delivery_request_id,customer_id,opportunity_id,recovery_id,intervention_id,reply_token_hash)
  values (v_tenant,v_delivery_a,v_customer_a,v_opp_a,v_sequence_a,v_intervention_a,repeat('a',64))
  returning id into v_conversation_a;
  insert into henvalt.customer_conversations(tenant_id,delivery_request_id,customer_id,opportunity_id,recovery_id,intervention_id,reply_token_hash)
  values (v_tenant,v_delivery_b,v_customer_b,v_opp_b,v_sequence_b,v_intervention_b,repeat('b',64))
  returning id into v_conversation_b;

  insert into henvalt.conversation_messages(tenant_id,conversation_id,provider_event_id,sender_email,recipient_email,body_text)
  values (v_tenant,v_conversation_a,v_provider_a,'merchant@example.invalid',v_email,'Store A conversation')
  returning id into v_conversation_message_a;
  insert into henvalt.conversation_messages(tenant_id,conversation_id,provider_event_id,sender_email,recipient_email,body_text)
  values (v_tenant,v_conversation_b,v_provider_b,'merchant@example.invalid',v_email,'Store B conversation')
  returning id into v_conversation_message_b;

  insert into henvalt.messages(tenant_id,intervention_id,channel,recipient,body)
  values (v_tenant,v_intervention_a,'EMAIL',v_email,'Store A recovery message')
  returning id into v_message_a;
  insert into henvalt.messages(tenant_id,intervention_id,channel,recipient,body)
  values (v_tenant,v_intervention_b,'EMAIL',v_email,'Store B recovery message')
  returning id into v_message_b;

  insert into henvalt.tracking_tokens(tenant_id,intervention_id,token,destination_url)
  values (v_tenant,v_intervention_a,'track-a-'||gen_random_uuid()::text,'https://store-a.example.invalid')
  returning id into v_tracking_a;
  insert into henvalt.tracking_tokens(tenant_id,intervention_id,token,destination_url)
  values (v_tenant,v_intervention_b,'track-b-'||gen_random_uuid()::text,'https://store-b.example.invalid')
  returning id into v_tracking_b;

  insert into henvalt.unsubscribe_tokens(tenant_id,customer_id,token_hash)
  values (v_tenant,v_customer_a,'unsub-a-'||gen_random_uuid()::text)
  returning id into v_unsubscribe_a;
  insert into henvalt.unsubscribe_tokens(tenant_id,customer_id,token_hash)
  values (v_tenant,v_customer_b,'unsub-b-'||gen_random_uuid()::text)
  returning id into v_unsubscribe_b;

  insert into henvalt.webhook_events(tenant_id,source_event_id,topic,idempotency_key,payload,shopify_connection_id)
  values (v_tenant,'webhook-a-'||gen_random_uuid()::text,'customers/update','webhook-a-'||gen_random_uuid()::text,
    jsonb_build_object('customer',jsonb_build_object('id',v_customer_id_a,'email',v_email)),v_conn_a)
  returning id into v_webhook_a;
  insert into henvalt.webhook_events(tenant_id,source_event_id,topic,idempotency_key,payload,shopify_connection_id)
  values (v_tenant,'webhook-b-'||gen_random_uuid()::text,'customers/update','webhook-b-'||gen_random_uuid()::text,
    jsonb_build_object('customer',jsonb_build_object('id',v_customer_id_b,'email',v_email)),v_conn_b)
  returning id into v_webhook_b;

  insert into henvalt.canonical_events(tenant_id,event_type,event_class,source,customer_reference,email,idempotency_key,shopify_connection_id)
  values (v_tenant,'checkout_started','RECOVERABLE','shopify',v_customer_id_a,v_email,'event-a-'||gen_random_uuid()::text,v_conn_a)
  returning id into v_event_a;
  insert into henvalt.canonical_events(tenant_id,event_type,event_class,source,customer_reference,email,idempotency_key,shopify_connection_id)
  values (v_tenant,'checkout_started','RECOVERABLE','shopify',v_customer_id_b,v_email,'event-b-'||gen_random_uuid()::text,v_conn_b)
  returning id into v_event_b;

  insert into henvalt.email_suppressions(tenant_id,customer_id,email_normalized,reason,source)
  values (v_tenant,v_customer_a,v_email,'customer_request','test')
  returning id into v_suppression_id;

  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);

  if coalesce((v_result->>'found')::boolean,false) is not true
     or coalesce((v_result->>'review_required')::boolean,false) is true then
    raise exception 'expanded Store A export unexpectedly withheld: %',v_result;
  end if;

  if not exists(select 1 from jsonb_array_elements(v_result->'sessions') x where x->>'id'=v_session_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'sessions') x where x->>'id'=v_session_b::text) then
    raise exception 'session isolation failed';
  end if;
  if not exists(
    select 1 from jsonb_array_elements(v_result->'session_aliases') x
    where x->>'alias_reference' like 'session-alias-a-%'
  ) then
    raise exception 'Store A session alias missing from privacy export';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'opportunities') x where x->>'id'=v_opp_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'opportunities') x where x->>'id'=v_opp_b::text) then
    raise exception 'opportunity isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'recovery_sequences') x where x->>'id'=v_sequence_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'recovery_sequences') x where x->>'id'=v_sequence_b::text) then
    raise exception 'recovery sequence isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'recovery_interventions') x where x->>'id'=v_intervention_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'recovery_interventions') x where x->>'id'=v_intervention_b::text) then
    raise exception 'intervention isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'delivery_requests') x where x->>'id'=v_delivery_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'delivery_requests') x where x->>'id'=v_delivery_b::text) then
    raise exception 'delivery request isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'delivery_attempts') x where x->>'id'=v_attempt_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'delivery_attempts') x where x->>'id'=v_attempt_b::text) then
    raise exception 'delivery attempt isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'provider_events') x where x->>'id'=v_provider_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'provider_events') x where x->>'id'=v_provider_b::text) then
    raise exception 'provider event isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'conversations') x where x->>'id'=v_conversation_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'conversations') x where x->>'id'=v_conversation_b::text) then
    raise exception 'conversation isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'conversation_messages') x where x->>'id'=v_conversation_message_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'conversation_messages') x where x->>'id'=v_conversation_message_b::text) then
    raise exception 'conversation message isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'messages') x where x->>'id'=v_message_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'messages') x where x->>'id'=v_message_b::text) then
    raise exception 'message isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'tracking_tokens') x where x->>'id'=v_tracking_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'tracking_tokens') x where x->>'id'=v_tracking_b::text) then
    raise exception 'tracking token isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'unsubscribe_tokens') x where x->>'id'=v_unsubscribe_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'unsubscribe_tokens') x where x->>'id'=v_unsubscribe_b::text) then
    raise exception 'unsubscribe token isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'webhook_events') x where x->>'id'=v_webhook_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'webhook_events') x where x->>'id'=v_webhook_b::text) then
    raise exception 'webhook event isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'events') x where x->>'id'=v_event_a::text)
     or exists(select 1 from jsonb_array_elements(v_result->'events') x where x->>'id'=v_event_b::text) then
    raise exception 'canonical event isolation failed';
  end if;
  if not exists(select 1 from jsonb_array_elements(v_result->'email_suppressions') x where x->>'customer_id'=v_customer_a::text) then
    raise exception 'customer-linked suppression missing from export';
  end if;

  -- The tenant-wide suppression key is unique by email, not store. If the
  -- same email suppression is attached to Store B's customer, Store A's
  -- export must be withheld rather than silently omitting an ambiguous record.
  update henvalt.email_suppressions
  set customer_id=v_customer_b
  where id=v_suppression_id;

  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true
     or v_result->>'reason' <> 'customer_export_contains_unscoped_tenant_records' then
    raise exception 'cross-store email suppression ambiguity did not force manual review';
  end if;

  update henvalt.email_suppressions
  set customer_id=v_customer_a
  where id=v_suppression_id;

  -- Legacy unpinned order linked to this customer cannot be silently omitted.
  insert into henvalt.orders(
    tenant_id,shopify_connection_id,customer_id,shopify_order_id,total_value,currency
  ) values (
    v_tenant,null,v_customer_a,'unpinned-order-'||gen_random_uuid()::text,12,'USD'
  ) returning id into v_unscoped_order;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'unpinned order linked to customer did not force manual review';
  end if;
  delete from henvalt.orders where id=v_unscoped_order;

  -- Legacy unpinned intervention linked to this opportunity cannot be omitted.
  insert into henvalt.recovery_interventions(
    tenant_id,shopify_connection_id,sequence_id,opportunity_id,channel,step_number,idempotency_key,recipient_reference
  ) values (
    v_tenant,null,v_sequence_a,v_opp_a,'EMAIL',9,'unpinned-intervention-'||gen_random_uuid()::text,v_email
  ) returning id into v_unscoped_intervention;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'unpinned intervention linked to opportunity did not force manual review';
  end if;
  delete from henvalt.recovery_interventions where id=v_unscoped_intervention;

  -- A Store A order that points to Store B's checkout must be withheld.
  insert into henvalt.orders(
    tenant_id,shopify_connection_id,customer_id,shopify_order_id,checkout_id,total_value,currency
  ) values (
    v_tenant,v_conn_a,v_customer_a,'bad-order-'||gen_random_uuid()::text,v_checkout_b,15,'USD'
  ) returning id into v_bad_order;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store order checkout relationship did not force manual review';
  end if;
  delete from henvalt.orders where id=v_bad_order;

  -- An order tied to Store A but carrying Store B's session reference is ambiguous.
  insert into henvalt.orders(
    tenant_id,shopify_connection_id,customer_id,shopify_order_id,checkout_id,
    total_value,currency,session_reference
  ) values (
    v_tenant,v_conn_a,v_customer_a,'bad-order-session-'||gen_random_uuid()::text,v_checkout_a,
    16,'USD',(select s.session_reference from henvalt.sessions s where s.id=v_session_b)
  ) returning id into v_bad_order;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store order session reference did not force manual review';
  end if;
  delete from henvalt.orders where id=v_bad_order;

  -- Same cross-store checkout link must be rejected on an opportunity.
  insert into henvalt.opportunities(
    tenant_id,shopify_connection_id,customer_id,checkout_id,opportunity_type,value_at_risk,currency,idempotency_key
  ) values (
    v_tenant,v_conn_a,v_customer_a,v_checkout_b,'ABANDONED_CHECKOUT',15,'USD','bad-opp-'||gen_random_uuid()::text
  ) returning id into v_bad_opportunity;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store opportunity checkout relationship did not force manual review';
  end if;
  delete from henvalt.opportunities where id=v_bad_opportunity;

  -- An otherwise Store A opportunity cannot reference Store B's source event.
  insert into henvalt.opportunities(
    tenant_id,shopify_connection_id,customer_id,checkout_id,source_event_id,
    opportunity_type,value_at_risk,currency,idempotency_key
  ) values (
    v_tenant,v_conn_a,v_customer_a,v_checkout_a,v_event_b,
    'ABANDONED_CHECKOUT',18,'USD','bad-opp-event-'||gen_random_uuid()::text
  ) returning id into v_bad_opportunity;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store opportunity source event did not force manual review';
  end if;
  delete from henvalt.opportunities where id=v_bad_opportunity;

  -- A Store A session referenced by a Store A checkout but assigned to Store B's customer is ambiguous.
  update henvalt.checkouts c
  set session_reference=(select s.session_reference from henvalt.sessions s where s.id=v_session_a)
  where c.id=v_checkout_a;
  update henvalt.sessions set customer_id=v_customer_b where id=v_session_a;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store session customer relationship did not force manual review';
  end if;
  update henvalt.sessions set customer_id=v_customer_a where id=v_session_a;

  -- Mixed-store recovery sequence reference must withhold the export.
  insert into henvalt.recovery_interventions(
    tenant_id,shopify_connection_id,sequence_id,opportunity_id,channel,step_number,idempotency_key,recipient_reference
  ) values (
    v_tenant,v_conn_a,v_sequence_b,v_opp_a,'EMAIL',2,'bad-sequence-'||gen_random_uuid()::text,v_email
  ) returning id into v_bad_intervention;

  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true
     or v_result->>'reason' <> 'customer_export_contains_unscoped_tenant_records' then
    raise exception 'mixed-store recovery sequence link did not force manual review';
  end if;
  delete from henvalt.recovery_interventions where id=v_bad_intervention;

  -- Mixed-store opportunity reference on a connection-A delivery request must withhold.
  insert into henvalt.delivery_requests(
    tenant_id,shopify_connection_id,intervention_id,opportunity_id,channel,delivery_mode,recipient_reference,idempotency_key
  ) values (
    v_tenant,v_conn_a,v_intervention_a,v_opp_b,'EMAIL','HENVALT_MANAGED',v_email,'bad-delivery-'||gen_random_uuid()::text
  ) returning id into v_bad_delivery;

  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store delivery opportunity link did not force manual review';
  end if;
  delete from henvalt.delivery_requests where id=v_bad_delivery;

  -- Operational delivery incidents may contain customer data; do not silently omit them.
  insert into henvalt.delivery_generation_incidents(
    tenant_id,intervention_id,delivery_request_id,incident_type,details
  ) values (
    v_tenant,v_intervention_a,v_delivery_a,'LATE_PROVIDER_ACCEPTANCE',
    jsonb_build_object('recipient',v_email)
  ) returning id into v_incident_id;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'delivery generation incident did not force manual review';
  end if;
  delete from henvalt.delivery_generation_incidents where id=v_incident_id;

  -- Delivery request must not reference a recovery sequence from Store B.
  insert into henvalt.delivery_requests(
    tenant_id,shopify_connection_id,intervention_id,opportunity_id,recovery_id,
    channel,delivery_mode,recipient_reference,idempotency_key
  ) values (
    v_tenant,v_conn_a,v_intervention_a,v_opp_a,v_sequence_b,
    'EMAIL','HENVALT_MANAGED',v_email,'bad-delivery-recovery-'||gen_random_uuid()::text
  ) returning id into v_bad_delivery_recovery;
  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store delivery recovery relationship did not force manual review';
  end if;
  delete from henvalt.delivery_requests where id=v_bad_delivery_recovery;

  -- Conversation linked to Store A customer but Store B delivery must withhold.
  insert into henvalt.customer_conversations(
    tenant_id,delivery_request_id,customer_id,opportunity_id,recovery_id,intervention_id,reply_token_hash
  ) values (
    v_tenant,v_delivery_b_mismatch,v_customer_a,v_opp_a,v_sequence_a,v_intervention_a,repeat('c',64)
  ) returning id into v_bad_conversation;

  v_result := henvalt.export_shopify_customer_data_scoped(v_tenant,v_conn_a,v_customer_id_a,v_email);
  if coalesce((v_result->>'review_required')::boolean,false) is not true then
    raise exception 'mixed-store conversation relationship did not force manual review';
  end if;
  delete from henvalt.customer_conversations where id=v_bad_conversation;
end;
$test$;

rollback;
