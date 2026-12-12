-- Candidate integration test for the connection-pinned privacy receipt RPC.
-- Run only in a disposable PostgreSQL database after applying the candidate migration.
-- Entire test is rolled back; it creates no durable fixtures.

begin;

do $test$
declare
  v_tenant uuid;
  v_connection_a uuid;
  v_connection_b uuid;
  v_request_a uuid;
  v_request_duplicate uuid;
  v_status text;
  v_domain_a text := 'privacy-a-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_domain_b text := 'privacy-b-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_hash text := repeat('a', 64);
  v_failed boolean := false;
begin
  insert into henvalt.tenants(name)
  values ('Disposable Shopify privacy isolation test')
  returning id into v_tenant;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain_a, 'test-shop-a-' || gen_random_uuid()::text)
  returning id into v_connection_a;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain_b, 'test-shop-b-' || gen_random_uuid()::text)
  returning id into v_connection_b;

  -- A valid receipt is durably pinned to exactly the verified connection.
  select r.id, r.status into v_request_a, v_status
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection_a, v_domain_a,
    (select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a),
    'customers/redact', 'test-webhook-a', v_hash, 'customer-100', null,
    jsonb_build_object('shop_id',(select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a)),
    'PENDING'
  ) r;

  if v_request_a is null or v_status <> 'PENDING' then
    raise exception 'valid receipt was not persisted as PENDING';
  end if;

  if not exists (
    select 1 from henvalt.shopify_privacy_requests
    where id=v_request_a and shopify_connection_id=v_connection_a
  ) then
    raise exception 'receipt did not retain its verified connection ID';
  end if;

  -- Exact replay must return the same receipt, not create another row.
  select r.id into v_request_duplicate
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection_a, v_domain_a,
    (select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a),
    'customers/redact', 'test-webhook-a', v_hash, 'customer-100', null,
    jsonb_build_object('shop_id',(select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a)),
    'PENDING'
  ) r;

  if v_request_duplicate is distinct from v_request_a then
    raise exception 'exact replay did not return original receipt';
  end if;

  -- Same signed body/domain/topic with a different webhook ID must remain idempotent.
  select r.id into v_request_duplicate
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection_a, v_domain_a,
    (select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a),
    'customers/redact', 'test-webhook-a-replay', v_hash, 'customer-100', null,
    jsonb_build_object('shop_id',(select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a)),
    'PENDING'
  ) r;

  if v_request_duplicate is distinct from v_request_a then
    raise exception 'signed-payload replay did not return original receipt';
  end if;

  -- Reusing a webhook ID for Store B must be rejected, even under the same tenant.
  begin
    perform *
    from henvalt.persist_shopify_privacy_request(
      v_tenant, v_connection_b, v_domain_b,
      (select shopify_shop_id from henvalt.shopify_connections where id=v_connection_b),
      'customers/redact', 'test-webhook-a', repeat('b',64), 'customer-200', null,
      jsonb_build_object('shop_id',(select shopify_shop_id from henvalt.shopify_connections where id=v_connection_b)),
      'PENDING'
    );
  exception when others then
    v_failed := true;
  end;

  if not v_failed then
    raise exception 'cross-connection webhook ID reuse was not rejected';
  end if;

  -- A mismatched tenant/domain/shop ID tuple must fail before receipt persistence.
  v_failed := false;
  begin
    perform *
    from henvalt.persist_shopify_privacy_request(
      v_tenant, v_connection_a, v_domain_b,
      (select shopify_shop_id from henvalt.shopify_connections where id=v_connection_a),
      'shop/redact', 'test-webhook-mismatch', repeat('c',64), null, null,
      '{}'::jsonb, 'PENDING'
    );
  exception when others then
    v_failed := true;
  end;

  if not v_failed then
    raise exception 'mismatched connection identity was not rejected';
  end if;

  -- No test receipt may be silently attached to Store B.
  if exists (
    select 1 from henvalt.shopify_privacy_requests
    where webhook_id in ('test-webhook-a','test-webhook-a-replay')
      and shopify_connection_id is distinct from v_connection_a
  ) then
    raise exception 'receipt connection scope changed unexpectedly';
  end if;
end;
$test$;

rollback;
