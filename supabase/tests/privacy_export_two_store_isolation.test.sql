-- Disposable PostgreSQL regression test for Shopify customer export isolation.
-- Apply candidate migrations 001, 002, and 004 first.
-- Uses two stores under one tenant with the SAME email and different Shopify IDs.
-- All fixtures are synthetic and the transaction is rolled back.

begin;

do $test$
declare
  v_tenant uuid;
  v_connection_a uuid;
  v_connection_b uuid;
  v_customer_a uuid;
  v_customer_b uuid;
  v_checkout_a uuid;
  v_checkout_b uuid;
  v_order_a uuid;
  v_order_b uuid;
  v_shop_id_a text := 'store-a-' || gen_random_uuid()::text;
  v_shop_id_b text := 'store-b-' || gen_random_uuid()::text;
  v_domain_a text := 'store-a-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_domain_b text := 'store-b-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_customer_id_a text := 'customer-a-' || gen_random_uuid()::text;
  v_customer_id_b text := 'customer-b-' || gen_random_uuid()::text;
  v_result jsonb;
  v_shared_email text := 'shared-' || gen_random_uuid()::text || '@example.invalid';
begin
  insert into henvalt.tenants(name)
  values ('Disposable two-store privacy export isolation test')
  returning id into v_tenant;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain_a, v_shop_id_a)
  returning id into v_connection_a;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain_b, v_shop_id_b)
  returning id into v_connection_b;

  insert into henvalt.customers(
    tenant_id, shopify_connection_id, shopify_customer_id, email, first_name
  ) values (
    v_tenant, v_connection_a, v_customer_id_a, v_shared_email, 'Store A'
  ) returning id into v_customer_a;

  insert into henvalt.customers(
    tenant_id, shopify_connection_id, shopify_customer_id, email, first_name
  ) values (
    v_tenant, v_connection_b, v_customer_id_b, v_shared_email, 'Store B'
  ) returning id into v_customer_b;

  insert into henvalt.checkouts(
    tenant_id, shopify_connection_id, customer_id, shopify_checkout_id, email, total_value, currency, status
  ) values (
    v_tenant, v_connection_a, v_customer_a, 'checkout-a-' || gen_random_uuid()::text,
    v_shared_email, 41.00, 'USD', 'OPEN'
  ) returning id into v_checkout_a;

  insert into henvalt.checkouts(
    tenant_id, shopify_connection_id, customer_id, shopify_checkout_id, email, total_value, currency, status
  ) values (
    v_tenant, v_connection_b, v_customer_b, 'checkout-b-' || gen_random_uuid()::text,
    v_shared_email, 99.00, 'USD', 'OPEN'
  ) returning id into v_checkout_b;

  insert into henvalt.orders(
    tenant_id, shopify_connection_id, customer_id, shopify_order_id,
    checkout_id, total_value, currency
  ) values (
    v_tenant, v_connection_a, v_customer_a, 'order-a-' || gen_random_uuid()::text,
    v_checkout_a, 41.00, 'USD'
  ) returning id into v_order_a;

  insert into henvalt.orders(
    tenant_id, shopify_connection_id, customer_id, shopify_order_id,
    checkout_id, total_value, currency
  ) values (
    v_tenant, v_connection_b, v_customer_b, 'order-b-' || gen_random_uuid()::text,
    v_checkout_b, 99.00, 'USD'
  ) returning id into v_order_b;

  v_result := henvalt.export_shopify_customer_data_scoped(
    v_tenant, v_connection_a, v_customer_id_a, v_shared_email
  );

  if coalesce((v_result->>'found')::boolean, false) is not true
     or coalesce((v_result->>'review_required')::boolean, false) is true then
    raise exception 'Store A export did not return a scoped result: %', v_result;
  end if;

  if not exists (
    select 1 from jsonb_array_elements(v_result->'customer') x
    where x->>'shopify_customer_id' = v_customer_id_a
  ) then
    raise exception 'Store A customer is missing from Store A export';
  end if;

  if exists (
    select 1 from jsonb_array_elements(v_result->'customer') x
    where x->>'shopify_customer_id' = v_customer_id_b
  ) then
    raise exception 'Store B customer leaked into Store A export';
  end if;

  if not exists (
    select 1 from jsonb_array_elements(v_result->'checkouts') x
    where x->>'id' = v_checkout_a::text
  ) then
    raise exception 'Store A checkout is missing from Store A export';
  end if;

  if exists (
    select 1 from jsonb_array_elements(v_result->'checkouts') x
    where x->>'id' = v_checkout_b::text
  ) then
    raise exception 'Store B checkout leaked into Store A export';
  end if;

  if not exists (
    select 1 from jsonb_array_elements(v_result->'orders') x
    where x->>'id' = v_order_a::text
  ) then
    raise exception 'Store A order is missing from Store A export';
  end if;

  if exists (
    select 1 from jsonb_array_elements(v_result->'orders') x
    where x->>'id' = v_order_b::text
  ) then
    raise exception 'Store B order leaked into Store A export';
  end if;
end;
$test$;

rollback;
