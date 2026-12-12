-- Candidate regression test for the fail-closed customer data export.
-- Run only in a disposable PostgreSQL database after candidate migrations 001 and 002.
-- Entire test is rolled back and uses synthetic identifiers only.

begin;

do $test$
declare
  v_tenant uuid;
  v_connection uuid;
  v_shop_id text := 'privacy-export-test-' || gen_random_uuid()::text;
  v_domain text := 'privacy-export-' || replace(gen_random_uuid()::text, '-', '') || '.myshopify.com';
  v_request uuid;
  v_status text;
  v_lease record;
  v_result jsonb;
  v_finished boolean;
  v_webhook text := 'privacy-export-' || gen_random_uuid()::text;
begin

  if has_function_privilege(
    'service_role',
    'henvalt.export_shopify_customer_data(uuid,text,text)',
    'EXECUTE'
  ) then
    raise exception 'service_role still has direct EXECUTE on the tenant-wide exporter';
  end if;

  insert into henvalt.tenants(name)
  values ('Disposable privacy export fail-closed test')
  returning id into v_tenant;

  insert into henvalt.shopify_connections(tenant_id, shop_domain, shopify_shop_id)
  values (v_tenant, v_domain, v_shop_id)
  returning id into v_connection;

  select r.id, r.status into v_request, v_status
  from henvalt.persist_shopify_privacy_request(
    v_tenant, v_connection, v_domain, v_shop_id,
    'customers/data_request', v_webhook, repeat('d',64),
    'synthetic-customer-001', null,
    jsonb_build_object('shop_id',v_shop_id,'customer_email','synthetic@example.invalid'),
    'PENDING'
  ) r;

  if v_request is null or v_status <> 'PENDING' then
    raise exception 'test privacy request was not persisted';
  end if;

  select * into v_lease
  from henvalt.claim_shopify_privacy_request_by_id(v_request, 120);

  if v_lease.id is null or v_lease.lease_token is null then
    raise exception 'test privacy request could not be leased';
  end if;

  v_result := henvalt.export_shopify_customer_data_with_lease(v_request, v_lease.lease_token);

  if coalesce((v_result->>'review_required')::boolean, false) is not true
     or v_result->>'reason' <> 'connection_scoped_customer_export_not_implemented' then
    raise exception 'export did not fail closed with the expected review reason';
  end if;

  if exists (
    select 1 from henvalt.shopify_privacy_requests
    where id=v_request and (result_payload is not null or result_expires_at is not null)
  ) then
    raise exception 'unscoped export result was materialized in the privacy receipt';
  end if;

  v_finished := henvalt.finish_shopify_privacy_request(
    v_request, v_lease.lease_token, 'REVIEW_REQUIRED',
    'connection_scoped_customer_export_not_implemented'
  );

  if not v_finished then
    raise exception 'could not finalize fail-closed export request';
  end if;

  if not exists (
    select 1 from henvalt.shopify_privacy_requests
    where id=v_request
      and status='REVIEW_REQUIRED'
      and last_error='connection_scoped_customer_export_not_implemented'
      and result_payload is null
  ) then
    raise exception 'request was not durably left in REVIEW_REQUIRED without export data';
  end if;
end;
$test$;

rollback;
