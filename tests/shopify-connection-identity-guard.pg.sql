-- Disposable PostgreSQL 17 acceptance for the Shopify connection identity guard.
-- Exercises the real candidate lineage migrations before the identity guard.
create schema henvalt;
create role anon;
create role authenticated;
create role service_role;

create table henvalt.shopify_connections (
  id uuid primary key,
  tenant_id uuid not null,
  active boolean not null
);
create table henvalt.webhook_events (
  id uuid primary key, tenant_id uuid not null, source text not null,
  shopify_connection_id uuid, metadata jsonb not null default '{}',
  received_at timestamptz not null default now()
);
create table henvalt.canonical_events (
  id uuid primary key, tenant_id uuid not null, source text not null,
  shopify_connection_id uuid, webhook_event_id uuid, metadata jsonb not null default '{}'
);
create table henvalt.customers (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  metadata jsonb not null default '{}', note text
);
create table henvalt.checkouts (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  metadata jsonb not null default '{}', customer_id uuid
);
create table henvalt.orders (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  metadata jsonb not null default '{}', customer_id uuid, checkout_id uuid
);
create table henvalt.sessions (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  metadata jsonb not null default '{}', customer_id uuid
);
create table henvalt.opportunities (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  metadata jsonb not null default '{}', source_event_id uuid, customer_id uuid, checkout_id uuid
);
create table henvalt.recovery_sequences (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid, opportunity_id uuid
);
create table henvalt.recovery_interventions (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  opportunity_id uuid, sequence_id uuid
);
create table henvalt.delivery_requests (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid,
  intervention_id uuid, opportunity_id uuid
);
create table henvalt.delivery_attempts (
  id uuid primary key, tenant_id uuid not null, shopify_connection_id uuid, delivery_request_id uuid
);

insert into henvalt.shopify_connections(id,tenant_id,active) values
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','11111111-1111-4111-8111-111111111111',true),
 ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','11111111-1111-4111-8111-111111111111',true),
 ('cccccccc-cccc-4ccc-8ccc-cccccccccccc','22222222-2222-4222-8222-222222222222',true),
 ('dddddddd-dddd-4ddd-8ddd-dddddddddddd','11111111-1111-4111-8111-111111111111',false);

\echo 'Apply actual candidate connection lineage migrations'
\i supabase/migrations/202611260007_propagate_shopify_connection_to_recovery_graph.sql
\i supabase/migrations/202611260009_enforce_shopify_connection_parent_lineage.sql
\i supabase/migrations/20261126150000_guard_shopify_connection_identity_immutable.sql
\i supabase/migrations/20261126180000_order_shopify_connection_identity_guard_before_propagation.sql
\i supabase/migrations/20261126190000_guard_shopify_connection_identity_metadata_immutable.sql

-- Parent propagation trigger runs before the identity guard by PostgreSQL's
-- alphabetical trigger ordering. Both connections belong to the same tenant,
-- so lineage validation permits the attempted store switch; the identity guard
-- must reject it.
insert into henvalt.customers(id,tenant_id,metadata)
values ('eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
 '11111111-1111-4111-8111-111111111111',
 '{"shopify_connection_id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}');
do $$
begin
  begin
    update henvalt.customers
       set metadata=jsonb_set(metadata,'{shopify_connection_id}',
         '"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"')
     where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    raise exception 'FAIL: trigger-derived same-tenant store switch was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;

-- Metadata is also an identity source. Rewriting or clearing the metadata
-- connection id must be rejected before propagation can derive the column.
do $$
begin
  begin
    update henvalt.customers
       set metadata=jsonb_set(metadata,'{shopify_connection_id}',
         '"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"')
     where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    raise exception 'FAIL: metadata-derived same-tenant store switch was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
  begin
    update henvalt.customers
       set metadata=metadata-'shopify_connection_id'
     where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    raise exception 'FAIL: metadata identity clear was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;

-- Materialize the metadata-derived identity into the connection column first.
update henvalt.customers set metadata=metadata
 where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';

-- The identity guard runs before propagation, so direct attempts to clear an
-- established connection are rejected instead of silently normalized.
do $$
begin
  begin
    update henvalt.customers set shopify_connection_id=null
     where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    raise exception 'FAIL: established customer connection was cleared';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
  begin
    update henvalt.customers set tenant_id='22222222-2222-4222-8222-222222222222'
     where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    raise exception 'FAIL: established tenant was changed';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;

-- Webhook/canonical source identity is immutable after insert.
insert into henvalt.webhook_events(id,tenant_id,source)
values ('ffffffff-ffff-4fff-8fff-ffffffffffff','11111111-1111-4111-8111-111111111111','shopify');
do $$
begin
  begin
    update henvalt.webhook_events set source='other'
     where id='ffffffff-ffff-4fff-8fff-ffffffffffff';
    raise exception 'FAIL: webhook source rewrite was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_EVENT_SOURCE_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;
insert into henvalt.canonical_events(id,tenant_id,source)
values ('99999999-9999-4999-8999-999999999999','11111111-1111-4111-8111-111111111111','shopify');
do $$
begin
  begin
    update henvalt.canonical_events set source='other'
     where id='99999999-9999-4999-8999-999999999999';
    raise exception 'FAIL: canonical event source rewrite was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_EVENT_SOURCE_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;

-- First-time assignment is allowed only for an active same-tenant connection.
insert into henvalt.webhook_events(id,tenant_id,source)
values ('88888888-8888-4888-8888-888888888888','11111111-1111-4111-8111-111111111111','fixture');
update henvalt.webhook_events set shopify_connection_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
 where id='88888888-8888-4888-8888-888888888888';
do $$
begin
  begin
    update henvalt.webhook_events set shopify_connection_id=null
     where id='88888888-8888-4888-8888-888888888888';
    raise exception 'FAIL: established ingress connection was cleared';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_IMMUTABLE%' then raise; end if;
  end;
end $$;

insert into henvalt.webhook_events(id,tenant_id,source)
values ('77777777-7777-4777-8777-777777777777','11111111-1111-4111-8111-111111111111','fixture');
do $$
begin
  begin
    update henvalt.webhook_events set shopify_connection_id='cccccccc-cccc-4ccc-8ccc-cccccccccccc'
     where id='77777777-7777-4777-8777-777777777777';
    raise exception 'FAIL: cross-tenant initial assignment was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_TENANT_MISMATCH%' then raise; end if;
  end;
end $$;

insert into henvalt.webhook_events(id,tenant_id,source)
values ('66666666-6666-4666-8666-666666666666','11111111-1111-4111-8111-111111111111','fixture');
do $$
begin
  begin
    update henvalt.webhook_events set shopify_connection_id='dddddddd-dddd-4ddd-8ddd-dddddddddddd'
     where id='66666666-6666-4666-8666-666666666666';
    raise exception 'FAIL: inactive initial assignment was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_IDENTITY_TENANT_MISMATCH%' then raise; end if;
  end;
end $$;

-- Deactivation must not make unrelated fields immutable.
update henvalt.shopify_connections set active=false where id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
update henvalt.customers set note='unrelated safe update'
 where id='eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';

do $$
begin
  if (select count(*) from pg_trigger where tgname='trg_00_shopify_connection_identity_immutable' and not tgisinternal) <> 11 then
    raise exception 'FAIL: expected 11 identity triggers';
  end if;
  if has_function_privilege('anon','henvalt.guard_shopify_connection_identity_immutable()','EXECUTE')
     or has_function_privilege('authenticated','henvalt.guard_shopify_connection_identity_immutable()','EXECUTE') then
    raise exception 'FAIL: client role can execute identity guard';
  end if;
  if not has_function_privilege('service_role','henvalt.guard_shopify_connection_identity_immutable()','EXECUTE') then
    raise exception 'FAIL: service_role cannot execute identity guard';
  end if;
end $$;

-- Reactivate this fixture connection after the deactivation-specific assertions.
-- The lineage tests below need two active stores in the same tenant.
update henvalt.shopify_connections set active=true
 where id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

-- Exercise the cross-parent case that the shared parent variable previously
-- missed: event and customer must resolve to the same Shopify connection.
insert into henvalt.canonical_events(id,tenant_id,source,shopify_connection_id)
values ('12121212-1212-4212-8212-121212121212',
        '11111111-1111-4111-8111-111111111111','shopify',
        'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
insert into henvalt.customers(id,tenant_id,shopify_connection_id)
values ('13131313-1313-4313-8313-131313131313',
        '11111111-1111-4111-8111-111111111111',
        'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
insert into henvalt.orders(id,tenant_id,customer_id,metadata)
values ('14141414-1414-4414-8414-141414141414',
        '11111111-1111-4111-8111-111111111111',
        '13131313-1313-4313-8313-131313131313',
        '{"last_event_id":"12121212-1212-4212-8212-121212121212"}');
do $lineage$
begin
  if (select shopify_connection_id from henvalt.orders
      where id='14141414-1414-4414-8414-141414141414')
     is distinct from 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'::uuid then
    raise exception 'FAIL: matching event/customer lineage did not propagate';
  end if;
end $lineage$;

insert into henvalt.canonical_events(id,tenant_id,source,shopify_connection_id)
values ('15151515-1515-4515-8515-151515151515',
        '11111111-1111-4111-8111-111111111111','shopify',
        'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
insert into henvalt.customers(id,tenant_id,shopify_connection_id)
values ('16161616-1616-4616-8616-161616161616',
        '11111111-1111-4111-8111-111111111111',
        'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');
do $lineage$
begin
  begin
    insert into henvalt.orders(id,tenant_id,customer_id,metadata)
    values ('17171717-1717-4717-8717-171717171717',
            '11111111-1111-4111-8111-111111111111',
            '16161616-1616-4616-8616-161616161616',
            '{"last_event_id":"15151515-1515-4515-8515-151515151515"}');
    raise exception 'FAIL: order with cross-store event/customer parents was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CONNECTION_SCOPE_CUSTOMER_STORE_MISMATCH%' then raise; end if;
  end;
end $lineage$;

\echo 'PASS: real lineage triggers, identity immutability, source lock, tenant checks, deactivation behavior and grants'
