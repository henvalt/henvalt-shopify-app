-- CANDIDATE ONLY — do not apply to staging or production yet.
-- First additive step for pinning a verified Shopify connection to a privacy receipt.
-- Requires disposable PostgreSQL tests and a coordinated Edge Function update.

begin;

-- Fail before changing anything if the receipt schema is missing prerequisites
-- used by the replacement RPC. The live table currently has no signed_payload_hash.
do $preflight$
begin
  if to_regclass('henvalt.shopify_privacy_requests') is null
     or to_regclass('henvalt.shopify_connections') is null then
    raise exception 'privacy connection pin prerequisite tables are missing';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_schema='henvalt'
      and table_name='shopify_privacy_requests'
      and column_name='signed_payload_hash'
  ) then
    raise exception 'privacy connection pin blocked: shopify_privacy_requests.signed_payload_hash is missing; add and backfill it in a reviewed prerequisite migration first';
  end if;
end;
$preflight$;

alter table henvalt.shopify_privacy_requests
  add column if not exists shopify_connection_id uuid;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'henvalt.shopify_privacy_requests'::regclass
      and conname = 'shopify_privacy_requests_connection_fk'
  ) then
    alter table henvalt.shopify_privacy_requests
      add constraint shopify_privacy_requests_connection_fk
      foreign key (shopify_connection_id)
      references henvalt.shopify_connections(id)
      on delete set null
      not valid;
  end if;
end
$$;

create index if not exists shopify_privacy_requests_connection_idx
  on henvalt.shopify_privacy_requests (shopify_connection_id)
  where shopify_connection_id is not null;

-- Safe backfill only where tenant, domain, and Shopify's signed shop ID
-- identify exactly one existing connection. Ambiguous/unmatched receipts stay NULL.
with uniquely_resolved as (
  select r.id, min(c.id::text)::uuid as connection_id
  from henvalt.shopify_privacy_requests r
  join henvalt.shopify_connections c
    on c.tenant_id = r.tenant_id
   and lower(c.shop_domain) = lower(r.shop_domain)
   and c.shopify_shop_id = r.shopify_shop_id
  where r.shopify_connection_id is null
    and r.tenant_id is not null
  group by r.id
  having count(*) = 1
)
update henvalt.shopify_privacy_requests r
set shopify_connection_id = u.connection_id
from uniquely_resolved u
where r.id = u.id;

alter table henvalt.shopify_privacy_requests
  validate constraint shopify_privacy_requests_connection_fk;

-- New RPC signature. The old signature remains only for a coordinated cutover;
-- it must not be used by the new Edge Function after this migration is approved.
create or replace function henvalt.persist_shopify_privacy_request(
  p_tenant_id uuid,
  p_shopify_connection_id uuid,
  p_shop_domain text,
  p_shopify_shop_id text,
  p_topic text,
  p_webhook_id text,
  p_signed_payload_hash text,
  p_customer_id text,
  p_request_id text,
  p_payload jsonb,
  p_status text
)
returns table(id uuid, status text)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_id uuid;
  v_status text;
  v_hash text;
  v_connection_tenant uuid;
  v_connection_domain text;
  v_connection_shop_id text;
  v_existing_connection uuid;
begin
  if p_shop_domain is null
    or p_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
    or p_topic is null
    or p_topic not in ('customers/data_request','customers/redact','shop/redact')
    or p_shopify_shop_id is null
    or length(p_shopify_shop_id) < 1
    or p_webhook_id is null
    or length(p_webhook_id) < 1
    or length(p_webhook_id) > 128
    or p_signed_payload_hash is null
    or p_signed_payload_hash !~ '^[a-f0-9]{64}$'
    or p_payload is null
    or p_status is null
    or p_status not in ('PENDING','REVIEW_REQUIRED')
  then
    raise exception 'invalid privacy receipt';
  end if;

  if p_status = 'PENDING' then
    if p_tenant_id is null or p_shopify_connection_id is null then
      raise exception 'verified privacy receipt requires tenant and connection';
    end if;

    select c.tenant_id, lower(c.shop_domain), c.shopify_shop_id
      into v_connection_tenant, v_connection_domain, v_connection_shop_id
    from henvalt.shopify_connections c
    where c.id = p_shopify_connection_id
    for key share;

    if not found
      or v_connection_tenant is distinct from p_tenant_id
      or v_connection_domain is distinct from lower(p_shop_domain)
      or v_connection_shop_id is distinct from p_shopify_shop_id
    then
      raise exception 'privacy connection identity mismatch';
    end if;
  elsif p_shopify_connection_id is not null then
    -- REVIEW_REQUIRED receipts may pin a connection only if its identity is verified.
    select c.tenant_id, lower(c.shop_domain), c.shopify_shop_id
      into v_connection_tenant, v_connection_domain, v_connection_shop_id
    from henvalt.shopify_connections c
    where c.id = p_shopify_connection_id
    for key share;

    if not found
      or v_connection_tenant is distinct from p_tenant_id
      or v_connection_domain is distinct from lower(p_shop_domain)
      or v_connection_shop_id is distinct from p_shopify_shop_id
    then
      raise exception 'privacy connection identity mismatch';
    end if;
  end if;

  select r.id, r.status, r.signed_payload_hash, r.shopify_connection_id
    into v_id, v_status, v_hash, v_existing_connection
  from henvalt.shopify_privacy_requests r
  where r.webhook_id = p_webhook_id
  for update;

  if found then
    if v_hash is distinct from p_signed_payload_hash
      or v_existing_connection is distinct from p_shopify_connection_id
    then
      raise exception 'webhook_id_payload_or_connection_mismatch';
    end if;
    return query select v_id, v_status;
    return;
  end if;

  select r.id, r.status, r.shopify_connection_id
    into v_id, v_status, v_existing_connection
  from henvalt.shopify_privacy_requests r
  where r.shop_domain = p_shop_domain
    and r.topic = p_topic
    and r.signed_payload_hash = p_signed_payload_hash
  for update;

  if found then
    if v_existing_connection is distinct from p_shopify_connection_id then
      raise exception 'signed_payload_connection_mismatch';
    end if;
    return query select v_id, v_status;
    return;
  end if;

  insert into henvalt.shopify_privacy_requests (
    tenant_id, shopify_connection_id, shop_domain, shopify_shop_id, topic,
    webhook_id, signed_payload_hash, customer_id, request_id, payload, status
  ) values (
    p_tenant_id, p_shopify_connection_id, lower(p_shop_domain), p_shopify_shop_id, p_topic,
    p_webhook_id, p_signed_payload_hash, p_customer_id, p_request_id, p_payload, p_status
  )
  on conflict do nothing
  returning shopify_privacy_requests.id, shopify_privacy_requests.status
    into v_id, v_status;

  if found then
    return query select v_id, v_status;
    return;
  end if;

  -- Resolve concurrent inserts without allowing an unsigned webhook ID or a
  -- different connection identity to widen the scope.
  select r.id, r.status, r.signed_payload_hash, r.shopify_connection_id
    into v_id, v_status, v_hash, v_existing_connection
  from henvalt.shopify_privacy_requests r
  where r.webhook_id = p_webhook_id
  for update;

  if found then
    if v_hash is distinct from p_signed_payload_hash
      or v_existing_connection is distinct from p_shopify_connection_id
    then
      raise exception 'webhook_id_payload_or_connection_mismatch';
    end if;
    return query select v_id, v_status;
    return;
  end if;

  select r.id, r.status, r.shopify_connection_id
    into v_id, v_status, v_existing_connection
  from henvalt.shopify_privacy_requests r
  where r.shop_domain = lower(p_shop_domain)
    and r.topic = p_topic
    and r.signed_payload_hash = p_signed_payload_hash
  for update;

  if found then
    if v_existing_connection is distinct from p_shopify_connection_id then
      raise exception 'signed_payload_connection_mismatch';
    end if;
    return query select v_id, v_status;
    return;
  end if;

  raise exception 'privacy_receipt_persist_race_unresolved';
end;
$function$;

revoke all on function henvalt.persist_shopify_privacy_request(
  uuid, uuid, text, text, text, text, text, text, text, jsonb, text
) from public, anon, authenticated;
grant execute on function henvalt.persist_shopify_privacy_request(
  uuid, uuid, text, text, text, text, text, text, text, jsonb, text
) to service_role;

commit;
