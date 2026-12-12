\set ON_ERROR_STOP on
create schema if not exists henvalt;
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
do $roles$
begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role; end if;
end
$roles$;
do $types$
begin
  if not exists (select 1 from pg_type t join pg_namespace n on n.oid=t.typnamespace where n.nspname='henvalt' and t.typname='job_status') then
    create type henvalt.job_status as enum ('QUEUED','CLAIMED','RUNNING','RETRY_WAIT','FAILED','DONE');
  end if;
end
$types$;
create table henvalt.tenants (
  id uuid primary key,
  status text not null
);
create table henvalt.shopify_connections (
  id uuid primary key,
  tenant_id uuid not null,
  shop_domain text not null,
  active boolean not null default true
);
create table henvalt.webhook_events (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  source text not null,
  source_event_id text not null,
  topic text not null,
  idempotency_key text not null,
  payload jsonb not null,
  received_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,
  shopify_connection_id uuid,
  processing_status text not null default 'PROCESSING',
  processed_at timestamptz,
  unique (tenant_id, source, source_event_id),
  unique (tenant_id, idempotency_key)
);
