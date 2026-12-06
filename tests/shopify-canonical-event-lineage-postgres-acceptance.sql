\set ON_ERROR_STOP on

-- Dedicated, minimal PostgreSQL acceptance fixture for the Shopify canonical
-- event connection-lineage trigger. This is intentionally separate from the
-- sender-snapshot fixture: it models only the parent tables and columns needed
-- by migrations 202611260005 and 202611260006.
--
-- Run from repository root:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f tests/shopify-canonical-event-lineage-postgres-acceptance.sql
--
-- Use a disposable PostgreSQL 17 database. This file creates its own schema.

do $roles$
begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin; end if;
end
$roles$;

create schema henvalt;

create table henvalt.tenants (
  id uuid primary key,
  status text not null
);

create table henvalt.shopify_connections (
  id uuid primary key,
  tenant_id uuid not null references henvalt.tenants(id),
  shop_domain text not null,
  active boolean not null default true
);

create table henvalt.webhook_events (
  id uuid primary key,
  tenant_id uuid not null references henvalt.tenants(id),
  source text not null,
  source_event_id text not null,
  topic text not null,
  idempotency_key text not null,
  payload jsonb not null default '{}',
  received_at timestamptz not null default now(),
  metadata jsonb not null default '{}',
  shopify_connection_id uuid
);

create table henvalt.canonical_events (
  id uuid primary key,
  tenant_id uuid not null references henvalt.tenants(id),
  source text not null,
  webhook_event_id uuid,
  shopify_connection_id uuid,
  metadata jsonb not null default '{}',
  event_type text not null,
  occurred_at timestamptz not null default now()
);

\ir ../supabase/migrations/202611260005_capture_shopify_connection_at_ingress.sql
\ir ../supabase/migrations/202611260006_propagate_connection_scope_metadata.sql

insert into henvalt.tenants(id,status) values
 ('11111111-1111-4111-8111-111111111111','ACTIVE'),
 ('22222222-2222-4222-8222-222222222222','ACTIVE');

insert into henvalt.shopify_connections(id,tenant_id,shop_domain,active) values
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','11111111-1111-4111-8111-111111111111','lineage-a.myshopify.com',true),
 ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','22222222-2222-4222-8222-222222222222','lineage-b.myshopify.com',true);

insert into henvalt.webhook_events(
  id,tenant_id,source,source_event_id,topic,idempotency_key,payload,metadata
) values (
 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
 '11111111-1111-4111-8111-111111111111',
 'shopify','evt-lineage-a','orders/create','idem-lineage-a','{}',
 '{"shop_domain":"lineage-a.myshopify.com"}'
);

do $assert$
declare
  v_connection uuid;
  v_metadata jsonb;
begin
  insert into henvalt.canonical_events(
    id,tenant_id,source,webhook_event_id,event_type
  ) values (
    'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
    '11111111-1111-4111-8111-111111111111',
    'shopify',
    'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
    'ORDER_CREATED'
  );

  select shopify_connection_id,metadata
    into v_connection,v_metadata
    from henvalt.canonical_events
   where id='dddddddd-dddd-4ddd-8ddd-dddddddddddd';

  if v_connection is distinct from 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'::uuid then
    raise exception 'canonical event did not inherit authoritative connection';
  end if;
  if v_metadata->>'shopify_connection_id' is distinct from 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' then
    raise exception 'canonical event metadata did not inherit authoritative connection';
  end if;

  begin
    insert into henvalt.canonical_events(
      id,tenant_id,source,webhook_event_id,event_type
    ) values (
      'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee',
      '22222222-2222-4222-8222-222222222222',
      'shopify',
      'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
      'CROSS_TENANT_SHOULD_FAIL'
    );
    raise exception 'cross-tenant webhook parent was unexpectedly accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CANONICAL_EVENT_CONNECTION_SCOPE_MISSING%' then
      raise;
    end if;
  end;

  begin
    insert into henvalt.canonical_events(
      id,tenant_id,source,event_type
    ) values (
      'ffffffff-ffff-4fff-8fff-ffffffffffff',
      '11111111-1111-4111-8111-111111111111',
      'shopify',
      'MISSING_PARENT_SHOULD_FAIL'
    );
    raise exception 'Shopify canonical event without webhook parent was accepted';
  exception when check_violation then
    if sqlerrm not like '%SHOPIFY_CANONICAL_EVENT_WEBHOOK_REFERENCE_REQUIRED%' then
      raise;
    end if;
  end;

  -- Non-Shopify canonical events do not require a Shopify webhook parent.
  insert into henvalt.canonical_events(
    id,tenant_id,source,event_type
  ) values (
    '12121212-1212-4212-8212-121212121212',
    '11111111-1111-4111-8111-111111111111',
    'internal',
    'INTERNAL_EVENT'
  );
end
$assert$;

select 'shopify canonical event lineage acceptance passed' as result;
