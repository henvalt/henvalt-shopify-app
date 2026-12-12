-- Disposable regression for Shopify erasure fail-closed queue handling.
-- Apply candidate migrations 001 and 002 first.
-- Both topics must remain REVIEW_REQUIRED until connection-scoped erasure exists.
-- No customer or tenant data may be deleted or changed by this queue pass.
begin;

do $test$
declare
  v_tenant uuid;
  v_connection uuid;
  v_customer uuid;
  v_shop_id text := 'privacy-redact-' || gen_random_uuid()::text;
  v_domain text := 'privacy-redact-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_customer_id text := 'privacy-customer-' || gen_random_uuid()::text;
  v_customer_request uuid;
  v_shop_request uuid;
  v_status text;
  v_result jsonb;
begin
  insert into henvalt.tenants(name)
  values ('Disposable privacy erasure fail-closed test')
  returning id into v_tenant;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain, v_shop_id)
  returning id into v_connection;

  insert into henvalt.customers(
    tenant_id, shopify_connection_id, shopify_customer_id, email
  ) values (
    v_tenant, v_connection, v_customer_id, 'privacy-redact@example.invalid'
  ) returning id into v_customer;

  select r.id into v_customer_request
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection, v_domain, v_shop_id,
    'customers/redact', 'customer-redact-' || gen_random_uuid()::text,
    repeat('a',64), v_customer_id, null,
    jsonb_build_object('shop_id',v_shop_id,'customer',jsonb_build_object('id',v_customer_id)),
    'PENDING'
  ) r;

  select r.id into v_shop_request
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection, v_domain, v_shop_id,
    'shop/redact', 'shop-redact-' || gen_random_uuid()::text,
    repeat('b',64), null, null,
    jsonb_build_object('shop_id',v_shop_id),
    'PENDING'
  ) r;

  if v_customer_request is null or v_shop_request is null then
    raise exception 'privacy erasure receipts were not persisted';
  end if;

  v_result := henvalt.process_shopify_privacy_queue(2, 120);
  if coalesce((v_result->>'review_required')::integer, 0) <> 2
     or coalesce((v_result->>'failed')::integer, 0) <> 0 then
    raise exception 'privacy queue did not safely review both erasure requests: %', v_result;
  end if;

  select status into v_status
  from henvalt.shopify_privacy_requests
  where id=v_customer_request;

  if v_status <> 'REVIEW_REQUIRED' then
    raise exception 'customer redaction was not held for review; status=%', v_status;
  end if;

  if not exists (
    select 1 from henvalt.shopify_privacy_requests
    where id=v_customer_request
      and last_error='connection_scoped_customer_redaction_not_implemented'
  ) then
    raise exception 'customer redaction did not record the fail-closed reason';
  end if;

  if not exists (
    select 1 from henvalt.shopify_privacy_requests
    where id=v_shop_request
      and status='REVIEW_REQUIRED'
      and last_error='connection_scoped_shop_redaction_not_implemented'
  ) then
    raise exception 'shop redaction was not held for review with the expected reason';
  end if;

  if not exists (select 1 from henvalt.tenants where id=v_tenant)
     or not exists (select 1 from henvalt.shopify_connections where id=v_connection)
     or not exists (select 1 from henvalt.customers where id=v_customer) then
    raise exception 'fail-closed privacy queue unexpectedly deleted tenant, connection, or customer data';
  end if;
end;
$test$;

rollback;
