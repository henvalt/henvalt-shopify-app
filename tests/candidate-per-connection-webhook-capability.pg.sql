\set ON_ERROR_STOP on
drop trigger if exists trg_capture_shopify_webhook_connection_scope on henvalt.webhook_events;
create trigger trg_capture_shopify_webhook_connection_scope
before insert or update of shopify_connection_id, metadata, received_at
on henvalt.webhook_events
for each row execute function henvalt.capture_shopify_webhook_connection_scope();

create or replace function henvalt.ingest_shopify_webhook_with_replay_job(
  p_tenant_id uuid,
  p_source text,
  p_delivery_id text,
  p_topic text,
  p_idempotency_key text,
  p_payload jsonb,
  p_metadata jsonb
)
returns table(
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text
)
language plpgsql
as $function$
declare
  v_webhook_id uuid;
  v_status text;
begin
  select w.id, w.processing_status into v_webhook_id, v_status
    from henvalt.webhook_events w
   where w.tenant_id = p_tenant_id
     and w.source = p_source
     and (w.source_event_id = p_delivery_id or w.idempotency_key = p_idempotency_key)
   order by w.received_at desc
   limit 1
   for update;

  if found then
    return query select v_webhook_id,
      case when v_status = 'PROCESSED' then null::uuid else gen_random_uuid() end,
      case when v_status = 'PROCESSED' then null::henvalt.job_status else 'QUEUED'::henvalt.job_status end,
      true, false, v_status;
    return;
  end if;

  insert into henvalt.webhook_events(
    tenant_id, source, source_event_id, topic, idempotency_key, payload, metadata
  ) values (
    p_tenant_id, p_source, p_delivery_id, p_topic, p_idempotency_key, p_payload, p_metadata
  ) returning id into v_webhook_id;
  return query select v_webhook_id, gen_random_uuid(),
    'QUEUED'::henvalt.job_status, false, true, 'PROCESSING'::text;
end;
$function$;

insert into henvalt.tenants(id,status) values
  ('11111111-1111-4111-8111-111111111111','ACTIVE'),
  ('22222222-2222-4222-8222-222222222222','ACTIVE'),
  ('33333333-3333-4333-8333-333333333333','ACTIVE');

insert into henvalt.shopify_connections(id,tenant_id,shop_domain,active)
values
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','11111111-1111-4111-8111-111111111111','alpha.myshopify.com',true),
  ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','22222222-2222-4222-8222-222222222222','bravo.myshopify.com',true),
  ('cccccccc-cccc-4ccc-8ccc-cccccccccccc','33333333-3333-4333-8333-333333333333','charlie.myshopify.com',true);

do $acceptance$
declare
  v_result record;
  v_connection uuid;
begin
  if has_table_privilege('service_role', 'henvalt.shopify_connections', 'UPDATE') then
    raise exception 'service_role unexpectedly has direct table UPDATE privilege';
  end if;
  if has_function_privilege('authenticated',
       'henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)', 'EXECUTE') then
    raise exception 'authenticated unexpectedly can execute capability persistence RPC';
  end if;
  if not has_function_privilege('service_role',
       'henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)', 'EXECUTE') then
    raise exception 'service_role cannot execute capability persistence RPC';
  end if;

  if has_function_privilege('authenticated',
       'henvalt.retire_shopify_webhook_ingress_capabilities_v1(uuid,uuid,text,text)', 'EXECUTE') then
    raise exception 'authenticated unexpectedly can execute capability retirement RPC';
  end if;
  if not has_function_privilege('service_role',
       'henvalt.retire_shopify_webhook_ingress_capabilities_v1(uuid,uuid,text,text)', 'EXECUTE') then
    raise exception 'service_role cannot execute capability retirement RPC';
  end if;

  if henvalt.set_shopify_webhook_ingress_capability_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '11111111-1111-4111-8111-111111111111',
    'orders/create',
    repeat('a',64)
  ) is not true then
    raise exception 'service-role capability persistence RPC rejected valid connection';
  end if;

  if henvalt.set_shopify_webhook_ingress_capability_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '22222222-2222-4222-8222-222222222222',
    'orders/create',
    repeat('c',64)
  ) is not false then
    raise exception 'capability persistence RPC accepted mismatched tenant';
  end if;
  if henvalt.set_shopify_webhook_ingress_capability_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '11111111-1111-4111-8111-111111111111',
    'orders/paid',
    repeat('c',64)
  ) is not true then
    raise exception 'second topic capability could not be provisioned';
  end if;

  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-alpha',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'accepted' then
    raise exception 'valid capability was not accepted: %', row_to_json(v_result);
  end if;

  select shopify_connection_id into v_connection
    from henvalt.webhook_events where id=v_result.webhook_id;
  if v_connection <> 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'::uuid then
    raise exception 'webhook did not inherit exact connection identity';
  end if;

  -- The same delivery ID and exact raw body is idempotent.
  update henvalt.webhook_events set processing_status='PROCESSED', processed_at=now()
   where id=v_result.webhook_id;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-alpha',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'duplicate'
     or v_result.webhook_id is distinct from (
       select webhook_event_id from henvalt.shopify_webhook_delivery_receipts
        where shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
          and delivery_id='delivery-alpha'
     ) then
    raise exception 'same delivery ID did not resolve to its receipt: %', row_to_json(v_result);
  end if;

  -- Identical bytes with a different delivery ID are a distinct delivery.
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-alpha-distinct',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{"shopify_event_id":"shared-merchant-action"}'::jsonb
  );
  if v_result.http_status <> 200
     or v_result.result_status not in ('accepted','replay_accepted')
     or v_result.webhook_id = (
       select webhook_event_id from henvalt.shopify_webhook_delivery_receipts
        where shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
          and delivery_id='delivery-alpha'
     ) then
    raise exception 'different delivery ID with identical body was suppressed: %', row_to_json(v_result);
  end if;

  -- Same delivery ID with a different body is recorded as a conflict and acked.
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-alpha',
    'eyJpZCI6MTAxfQ==','{"id":101}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'delivery_identity_conflict'
     or v_result.webhook_id is null
     or (select count(*) from henvalt.shopify_webhook_delivery_conflicts
          where shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
            and delivery_id='delivery-alpha') <> 1 then
    raise exception 'same delivery ID with different body was not durably conflicted: %', row_to_json(v_result);
  end if;

  -- A delivery ID reused under another topic is also a conflict.
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('c',64),'alpha.myshopify.com','orders/paid','delivery-alpha',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'delivery_identity_conflict' then
    raise exception 'same delivery ID under another topic was not conflicted';
  end if;

  -- Same Event-Id is correlation only: a different delivery ID remains distinct.
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('c',64),'alpha.myshopify.com','orders/paid','delivery-paid-same-body',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{"shopify_event_id":"shared-merchant-action"}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status not in ('accepted','replay_accepted') then
    raise exception 'same Event-Id incorrectly suppressed a distinct delivery';
  end if;

  if henvalt.set_shopify_webhook_ingress_capability_v1(
    'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    '22222222-2222-4222-8222-222222222222',
    'orders/create',
    repeat('d',64)
  ) is not true then
    raise exception 'second connection capability could not be provisioned';
  end if;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('d',64),'bravo.myshopify.com','orders/create','delivery-bravo-same-body',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'accepted' then
    raise exception 'same body on a different connection was incorrectly suppressed';
  end if;

  -- New capability overlaps the previous one until destinations verify.
  -- Delivery identity remains the Webhook-Id, independent of capability rotation.
  if henvalt.set_shopify_webhook_ingress_capability_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '11111111-1111-4111-8111-111111111111',
    'orders/create',
    repeat('e',64)
  ) is not true then
    raise exception 'capability rotation failed';
  end if;
  if (select count(*) from henvalt.shopify_webhook_ingress_capabilities
       where shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
         and topic='orders/create') <> 2 then
    raise exception 'new capability did not overlap with previous capability';
  end if;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-old-overlap',
    'eyJpZCI6Nzd9','{"id":77}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'accepted' then
    raise exception 'old capability stopped working before destination verification';
  end if;
  if henvalt.retire_shopify_webhook_ingress_capabilities_v1(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    '11111111-1111-4111-8111-111111111111',
    'orders/create',
    repeat('e',64)
  ) is not true then
    raise exception 'verified old capability retirement failed';
  end if;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/create','delivery-old-retired',
    'eyJpZCI6ODh9','{"id":88}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 404 then
    raise exception 'retired old capability remained accepted';
  end if;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('e',64),'alpha.myshopify.com','orders/create','delivery-new-capability-same-body',
    'eyJpZCI6MX0=','{"id":1}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status not in ('accepted','replay_accepted') then
    raise exception 'new delivery ID with same body was suppressed across capability rotation';
  end if;

  begin
    insert into henvalt.webhook_events(
      tenant_id, source, source_event_id, topic, idempotency_key, payload, metadata
    ) values (
      '11111111-1111-4111-8111-111111111111',
      'shopify', 'legacy-domain-only', 'orders/create', 'legacy-domain-only',
      '{"id":99}'::jsonb, '{"shop_domain":"alpha.myshopify.com"}'::jsonb
    );
    raise exception 'legacy domain-only webhook insertion unexpectedly succeeded';
  exception when check_violation then
    null;
  end;

  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('a',64),'alpha.myshopify.com','orders/paid','delivery-topic-tamper',
    'eyJpZCI6NX0=','{"id":5}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 404 then
    raise exception 'capability for orders/create authorized orders/paid topic';
  end if;

  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('c',64),'alpha.myshopify.com','orders/paid','delivery-paid',
    'eyJpZCI6Nn0=','{"id":6}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'accepted' then
    raise exception 'topic-matched orders/paid capability was not accepted';
  end if;

  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('e',64),'bravo.myshopify.com','orders/create','delivery-cross-store',
    'eyJpZCI6Mn0=','{"id":2}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 404 then
    raise exception 'capability accepted a different shop domain';
  end if;

  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('c',64),'alpha.myshopify.com','orders/create','delivery-unknown',
    'eyJpZCI6M30=','{"id":3}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 404 then
    raise exception 'unknown capability was not rejected';
  end if;

  -- Delivery receipt tombstones survive event-row retention. The same
  -- delivery ID cannot create a new business event after retention.
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('e',64),'alpha.myshopify.com','orders/create','delivery-retention-test',
    'eyJpZCI6OTl9','{"id":99}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status not in ('accepted','replay_accepted') then
    raise exception 'retention tombstone setup event was not accepted';
  end if;
  v_connection := v_result.webhook_id;
  delete from henvalt.webhook_events where id=v_result.webhook_id;
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('e',64),'alpha.myshopify.com','orders/create','delivery-retention-test',
    'eyJpZCI6OTl9','{"id":99}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 200 or v_result.result_status <> 'duplicate'
     or v_result.webhook_id is distinct from v_connection then
    raise exception 'receipt tombstone did not suppress replay after event retention';
  end if;

  update henvalt.shopify_connections set active=false
   where id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  select * into v_result from henvalt.receive_shopify_webhook_capability_v1(
    repeat('e',64),'alpha.myshopify.com','orders/create','delivery-inactive',
    'eyJpZCI6NH0=','{"id":4}'::jsonb,'{}'::jsonb
  );
  if v_result.http_status <> 404 then
    raise exception 'inactive connection capability was not rejected';
  end if;
end
$acceptance$;

select henvalt.set_shopify_webhook_ingress_capability_v1(
  'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  '33333333-3333-4333-8333-333333333333',
  'orders/create',
  repeat('f',64)
);
