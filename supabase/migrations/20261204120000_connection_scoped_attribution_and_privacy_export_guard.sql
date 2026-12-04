-- Connection-scoped order attribution and fail-closed Shopify privacy export.
-- Candidate migration only. Historical rows remain NULL; no ownership is guessed.
begin;

alter table henvalt.order_attributions
  add column if not exists shopify_connection_id uuid;

alter table henvalt.shopify_privacy_requests
  add column if not exists shopify_connection_id uuid;

do $constraints$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='henvalt.order_attributions'::regclass
      and conname='order_attributions_shopify_connection_id_fkey'
  ) then
    alter table henvalt.order_attributions
      add constraint order_attributions_shopify_connection_id_fkey
      foreign key (shopify_connection_id)
      references henvalt.shopify_connections(id)
      on delete restrict;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid='henvalt.shopify_privacy_requests'::regclass
      and conname='shopify_privacy_requests_shopify_connection_id_fkey'
  ) then
    alter table henvalt.shopify_privacy_requests
      add constraint shopify_privacy_requests_shopify_connection_id_fkey
      foreign key (shopify_connection_id)
      references henvalt.shopify_connections(id)
      on delete set null;
  end if;
end;
$constraints$;

create index if not exists order_attributions_shopify_connection_idx
  on henvalt.order_attributions(shopify_connection_id, evaluated_at desc)
  where shopify_connection_id is not null;

create index if not exists shopify_privacy_requests_connection_idx
  on henvalt.shopify_privacy_requests(shopify_connection_id, topic, received_at)
  where shopify_connection_id is not null;

-- The attribution row inherits its identity from its exact parent order.
-- A tenant-only match is not enough when one tenant owns multiple Shopify stores.
create or replace function henvalt.capture_order_attribution_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_order_tenant_id uuid;
  v_order_connection_id uuid;
  v_connection_tenant_id uuid;
begin
  if new.order_id is null or new.tenant_id is null then
    raise exception 'ORDER_ATTRIBUTION_PARENT_IDENTITY_REQUIRED'
      using errcode='23514';
  end if;

  select o.tenant_id, o.shopify_connection_id
    into v_order_tenant_id, v_order_connection_id
    from henvalt.orders o
   where o.id = new.order_id
   for key share;

  if not found or v_order_tenant_id is distinct from new.tenant_id then
    raise exception 'ORDER_ATTRIBUTION_ORDER_TENANT_MISMATCH'
      using errcode='23514';
  end if;

  if tg_op = 'UPDATE'
     and old.shopify_connection_id is not null
     and (
       new.shopify_connection_id is distinct from old.shopify_connection_id
       or new.tenant_id is distinct from old.tenant_id
       or new.order_id is distinct from old.order_id
     ) then
    raise exception 'ORDER_ATTRIBUTION_CONNECTION_IDENTITY_IMMUTABLE'
      using errcode='23514';
  end if;

  if v_order_connection_id is null then
    if new.shopify_connection_id is not null then
      raise exception 'ORDER_ATTRIBUTION_UNSCOPED_ORDER_CANNOT_ACCEPT_CONNECTION'
        using errcode='23514';
    end if;
    return new;
  end if;

  if new.shopify_connection_id is not null
     and new.shopify_connection_id is distinct from v_order_connection_id then
    raise exception 'ORDER_ATTRIBUTION_CONNECTION_ORDER_MISMATCH'
      using errcode='23514';
  end if;

  select sc.tenant_id into v_connection_tenant_id
    from henvalt.shopify_connections sc
   where sc.id = v_order_connection_id;

  if not found or v_connection_tenant_id is distinct from new.tenant_id then
    raise exception 'ORDER_ATTRIBUTION_CONNECTION_TENANT_MISMATCH'
      using errcode='23514';
  end if;

  new.shopify_connection_id := v_order_connection_id;
  return new;
end;
$function$;

revoke all on function henvalt.capture_order_attribution_connection_scope()
  from public, anon, authenticated;
grant execute on function henvalt.capture_order_attribution_connection_scope()
  to service_role;

drop trigger if exists trg_capture_order_attribution_connection_scope
  on henvalt.order_attributions;
create trigger trg_capture_order_attribution_connection_scope
before insert or update of tenant_id, order_id, shopify_connection_id
on henvalt.order_attributions
for each row execute function henvalt.capture_order_attribution_connection_scope();

-- Re-evaluate attribution only within the same Shopify connection.
-- Orders without authoritative connection identity are deliberately non-billable.
create or replace function henvalt.evaluate_order_attribution(p_order_id uuid)
returns uuid
language plpgsql
security definer
set search_path = henvalt, pg_temp
as $function$
declare
  v_tenant_id uuid;
  v_connection_id uuid;
  v_customer_id uuid;
  v_checkout_id uuid;
  v_tracking_token text;
  v_total numeric(18,2);
  v_currency char(3);
  v_ordered_at timestamptz;
  v_recovery_id uuid;
  v_opportunity_id uuid;
  v_intervention_id uuid;
  v_tracking_match boolean := false;
  v_checkout_match boolean := false;
  v_customer_match boolean := false;
  v_confidence henvalt.attribution_confidence := 'UNATTRIBUTED';
  v_method text := 'none';
  v_existing uuid;
  v_sent_at timestamptz;
  v_delivered_at timestamptz;
  v_click_at timestamptz;
begin
  select tenant_id, shopify_connection_id, customer_id, checkout_id,
         tracking_token, total_value, currency, ordered_at
    into v_tenant_id, v_connection_id, v_customer_id, v_checkout_id,
         v_tracking_token, v_total, v_currency, v_ordered_at
  from henvalt.orders
  where id = p_order_id;

  if v_tenant_id is null then
    raise exception 'Order not found';
  end if;

  if v_connection_id is null then
    v_method := 'unscoped_order_no_billable_attribution';
  end if;

  -- 1. Confirmed attribution requires the exact HENVALT token, a recorded click,
  -- provider acceptance, and an exact match to the order's Shopify connection.
  if v_connection_id is not null
     and nullif(btrim(v_tracking_token), '') is not null then
    select rs.id, o.id, ri.id, ri.sent_at, ri.delivered_at, click.created_at
      into v_recovery_id, v_opportunity_id, v_intervention_id,
           v_sent_at, v_delivered_at, v_click_at
    from henvalt.tracking_tokens tt
    join henvalt.recovery_interventions ri
      on ri.id = tt.intervention_id
     and ri.tenant_id = tt.tenant_id
     and ri.shopify_connection_id = v_connection_id
    join henvalt.recovery_sequences rs
      on rs.id = ri.sequence_id
     and rs.tenant_id = ri.tenant_id
     and rs.shopify_connection_id = v_connection_id
    join henvalt.opportunities o
      on o.id = rs.opportunity_id
     and o.tenant_id = rs.tenant_id
     and o.shopify_connection_id = v_connection_id
    join lateral (
      select al.created_at
      from henvalt.audit_log al
      where al.tenant_id = tt.tenant_id
        and al.event_name = 'recovery_link_clicked'
        and al.entity_type = 'tracking_token'
        and al.entity_id = tt.id
        and al.created_at <= v_ordered_at
      order by al.created_at asc
      limit 1
    ) click on true
    where tt.tenant_id = v_tenant_id
      and tt.token = v_tracking_token
      and tt.created_at <= v_ordered_at
      and tt.expires_at >= v_ordered_at
      and coalesce(ri.delivered_at, ri.sent_at) is not null
      and coalesce(ri.delivered_at, ri.sent_at) <= v_ordered_at
      and (o.expires_at is null or v_ordered_at <= o.expires_at)
      and exists (
        select 1
        from henvalt.delivery_requests dr
        where dr.tenant_id = ri.tenant_id
          and dr.shopify_connection_id = v_connection_id
          and dr.intervention_id = ri.id
          and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at <= v_ordered_at
      )
    order by coalesce(ri.delivered_at, ri.sent_at) desc, ri.step_number desc
    limit 1;

    if v_intervention_id is not null then
      v_tracking_match := true;
      v_confidence := 'CONFIRMED';
      v_method := 'tracking_token+recorded_click+provider_acceptance';
    end if;
  end if;

  -- 2. Checkout match is only PROBABLE and must stay inside the same store.
  if v_connection_id is not null
     and not v_tracking_match
     and v_checkout_id is not null then
    select rs.id, o.id, ri.id, ri.sent_at, ri.delivered_at
      into v_recovery_id, v_opportunity_id, v_intervention_id,
           v_sent_at, v_delivered_at
    from henvalt.opportunities o
    join henvalt.recovery_sequences rs
      on rs.opportunity_id = o.id
     and rs.tenant_id = o.tenant_id
     and rs.shopify_connection_id = v_connection_id
    join henvalt.recovery_interventions ri
      on ri.sequence_id = rs.id
     and ri.tenant_id = rs.tenant_id
     and ri.shopify_connection_id = v_connection_id
    where o.tenant_id = v_tenant_id
      and o.shopify_connection_id = v_connection_id
      and o.checkout_id = v_checkout_id
      and coalesce(ri.delivered_at, ri.sent_at) is not null
      and coalesce(ri.delivered_at, ri.sent_at) <= v_ordered_at
      and (o.expires_at is null or v_ordered_at <= o.expires_at)
      and exists (
        select 1
        from henvalt.delivery_requests dr
        where dr.tenant_id = ri.tenant_id
          and dr.shopify_connection_id = v_connection_id
          and dr.intervention_id = ri.id
          and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at <= v_ordered_at
      )
    order by coalesce(ri.delivered_at, ri.sent_at) desc, ri.step_number desc
    limit 1;

    if v_intervention_id is not null then
      v_checkout_match := true;
      v_confidence := 'PROBABLE';
      v_method := 'checkout_match+provider_acceptance';
    end if;
  end if;

  -- 3. Customer-only matching is diagnostic evidence, never billable,
  -- and must not cross a Shopify connection.
  if v_connection_id is not null
     and v_confidence = 'UNATTRIBUTED'
     and v_customer_id is not null then
    select rs.id, o.id, ri.id, ri.sent_at, ri.delivered_at
      into v_recovery_id, v_opportunity_id, v_intervention_id,
           v_sent_at, v_delivered_at
    from henvalt.opportunities o
    join henvalt.recovery_sequences rs
      on rs.opportunity_id = o.id
     and rs.tenant_id = o.tenant_id
     and rs.shopify_connection_id = v_connection_id
    join henvalt.recovery_interventions ri
      on ri.sequence_id = rs.id
     and ri.tenant_id = rs.tenant_id
     and ri.shopify_connection_id = v_connection_id
    where o.tenant_id = v_tenant_id
      and o.shopify_connection_id = v_connection_id
      and o.customer_id = v_customer_id
      and coalesce(ri.delivered_at, ri.sent_at) is not null
      and coalesce(ri.delivered_at, ri.sent_at) <= v_ordered_at
      and (o.expires_at is null or v_ordered_at <= o.expires_at)
      and exists (
        select 1
        from henvalt.delivery_requests dr
        where dr.tenant_id = ri.tenant_id
          and dr.shopify_connection_id = v_connection_id
          and dr.intervention_id = ri.id
          and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at <= v_ordered_at
      )
    order by coalesce(ri.delivered_at, ri.sent_at) desc, ri.step_number desc
    limit 1;

    if v_intervention_id is not null then
      v_customer_match := true;
      v_confidence := 'POSSIBLE';
      v_method := 'customer_match_only_non_billable';
    end if;
  end if;

  select id into v_existing
  from henvalt.order_attributions
  where tenant_id = v_tenant_id
    and order_id = p_order_id
  limit 1;

  if v_existing is not null then
    update henvalt.order_attributions
    set shopify_connection_id = v_connection_id,
        recovery_id = v_recovery_id,
        opportunity_id = v_opportunity_id,
        matched_intervention_id = v_intervention_id,
        attribution_confidence = v_confidence,
        attribution_method = v_method,
        tracking_token_matched = v_tracking_match,
        checkout_matched = v_checkout_match,
        cart_matched = false,
        customer_matched = v_customer_match,
        attributed_value = case when v_confidence in ('CONFIRMED','PROBABLE')
                                then coalesce(v_total,0) else 0 end,
        evaluated_at = now(),
        metadata = jsonb_build_object(
          'engine_version','17.0',
          'method',v_method,
          'shopify_connection_id',v_connection_id,
          'connection_scope_enforced',true,
          'order_ordered_at',v_ordered_at,
          'intervention_sent_at',v_sent_at,
          'intervention_delivered_at',v_delivered_at,
          'tracking_click_at',v_click_at,
          'causality_requires_pre_order_delivery',true
        )
    where id = v_existing;
    return v_existing;
  end if;

  insert into henvalt.order_attributions (
    tenant_id, shopify_connection_id, order_id, recovery_id,
    opportunity_id, matched_intervention_id, attribution_confidence,
    attribution_method, tracking_token_matched, checkout_matched,
    cart_matched, customer_matched, attributed_value, evaluated_at, metadata
  ) values (
    v_tenant_id, v_connection_id, p_order_id, v_recovery_id,
    v_opportunity_id, v_intervention_id, v_confidence, v_method,
    v_tracking_match, v_checkout_match, false, v_customer_match,
    case when v_confidence in ('CONFIRMED','PROBABLE') then coalesce(v_total,0) else 0 end,
    now(),
    jsonb_build_object(
      'engine_version','17.0',
      'method',v_method,
      'shopify_connection_id',v_connection_id,
      'connection_scope_enforced',true,
      'order_ordered_at',v_ordered_at,
      'intervention_sent_at',v_sent_at,
      'intervention_delivered_at',v_delivered_at,
      'tracking_click_at',v_click_at,
      'causality_requires_pre_order_delivery',true
    )
  )
  returning id into v_existing;

  return v_existing;
end;
$function$;

revoke all on function henvalt.evaluate_order_attribution(uuid)
  from public, anon, authenticated;
grant execute on function henvalt.evaluate_order_attribution(uuid)
  to service_role;

-- Persist the connection identity only when the signed shop domain, signed
-- Shopify shop ID, and resolved tenant all identify one active connection.
-- An unmatched request is retained without tenant/connection scope for review.
create or replace function henvalt.persist_shopify_privacy_request(
  p_tenant_id uuid,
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
returns table (id uuid, status text)
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_id uuid;
  v_status text;
  v_hash text;
  v_connection_id uuid;
  v_resolved_tenant_id uuid;
  v_effective_tenant_id uuid;
  v_effective_status text;
begin
  if p_shop_domain is null or p_shop_domain !~ '^[a-z0-9][a-z0-9-]*\\.myshopify\\.com$'
    or p_topic is null or p_topic not in ('customers/data_request','customers/redact','shop/redact')
    or p_shopify_shop_id is null or length(p_shopify_shop_id) < 1
    or p_webhook_id is null or length(p_webhook_id) < 1 or length(p_webhook_id) > 128
    or p_signed_payload_hash is null or p_signed_payload_hash !~ '^[a-f0-9]{64}$'
    or p_payload is null
    or p_status is null or p_status not in ('PENDING','REVIEW_REQUIRED')
  then
    raise exception 'invalid privacy receipt';
  end if;

  select sc.id, sc.tenant_id
    into v_connection_id, v_resolved_tenant_id
  from henvalt.shopify_connections sc
  join henvalt.tenants t on t.id = sc.tenant_id
  where lower(sc.shop_domain) = lower(p_shop_domain)
    and sc.shopify_shop_id = p_shopify_shop_id
    and sc.tenant_id = p_tenant_id
    and sc.active = true
    and t.status = 'ACTIVE'
  limit 1;

  if found and v_resolved_tenant_id is not null then
    v_effective_tenant_id := v_resolved_tenant_id;
    v_effective_status := p_status;
  else
    v_connection_id := null;
    v_effective_tenant_id := null;
    v_effective_status := 'REVIEW_REQUIRED';
  end if;

  select r.id,r.status,r.signed_payload_hash
    into v_id,v_status,v_hash
  from henvalt.shopify_privacy_requests r
  where r.webhook_id=p_webhook_id
  for update;

  if found then
    if v_hash is distinct from p_signed_payload_hash then
      raise exception 'webhook_id_payload_mismatch';
    end if;
    if rtrim(coalesce(v_status,'')) = '' then
      raise exception 'privacy_receipt_existing_status_invalid';
    end if;
    return query select v_id,v_status;
    return;
  end if;

  select r.id,r.status
    into v_id,v_status
  from henvalt.shopify_privacy_requests r
  where r.shop_domain=p_shop_domain
    and r.topic=p_topic
    and r.signed_payload_hash=p_signed_payload_hash
  for update;

  if found then
    return query select v_id,v_status;
    return;
  end if;

  insert into henvalt.shopify_privacy_requests (
    tenant_id, shopify_connection_id, shop_domain, shopify_shop_id,
    topic, webhook_id, signed_payload_hash, customer_id, request_id,
    payload, status
  ) values (
    v_effective_tenant_id, v_connection_id, p_shop_domain, p_shopify_shop_id,
    p_topic, p_webhook_id, p_signed_payload_hash, p_customer_id, p_request_id,
    p_payload, v_effective_status
  )
  on conflict do nothing
  returning shopify_privacy_requests.id, shopify_privacy_requests.status
    into v_id, v_status;

  if found then
    return query select v_id,v_status;
    return;
  end if;

  select r.id,r.status,r.signed_payload_hash
    into v_id,v_status,v_hash
  from henvalt.shopify_privacy_requests r
  where r.webhook_id=p_webhook_id
  for update;

  if found then
    if v_hash is distinct from p_signed_payload_hash then
      raise exception 'webhook_id_payload_mismatch';
    end if;
    return query select v_id,v_status;
    return;
  end if;

  select r.id,r.status
    into v_id,v_status
  from henvalt.shopify_privacy_requests r
  where r.shop_domain=p_shop_domain
    and r.topic=p_topic
    and r.signed_payload_hash=p_signed_payload_hash
  for update;

  if found then
    return query select v_id,v_status;
    return;
  end if;

  raise exception 'privacy_receipt_persist_race_unresolved';
end;
$function$;

revoke all on function henvalt.persist_shopify_privacy_request(uuid,text,text,text,text,text,text,text,jsonb,text)
  from public, anon, authenticated;
grant execute on function henvalt.persist_shopify_privacy_request(uuid,text,text,text,text,text,text,text,jsonb,text)
  to service_role;

-- Do not create or serve a tenant-wide customer export while the underlying
-- customer/event/message model is not connection-scoped. A review-required
-- receipt is retained, but no export payload is produced.
create or replace function henvalt.export_shopify_customer_data_with_lease(
  p_privacy_request_id uuid,
  p_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_request henvalt.shopify_privacy_requests%rowtype;
  v_updated integer;
begin
  if p_privacy_request_id is null or p_lease_token is null then
    raise exception 'request id and lease token are required';
  end if;

  select * into v_request
  from henvalt.shopify_privacy_requests
  where id = p_privacy_request_id
  for update;

  if not found
    or v_request.topic <> 'customers/data_request'
    or v_request.status <> 'PROCESSING'
    or v_request.lease_token is distinct from p_lease_token
    or v_request.lease_expires_at is null
    or v_request.lease_expires_at <= now()
  then
    raise exception 'privacy request lease is not current';
  end if;

  update henvalt.shopify_privacy_requests
  set result_payload = null,
      result_expires_at = null,
      result_download_started_at = null,
      result_delivery_ack_token_hash = null,
      result_delivery_ack_expires_at = null,
      result_client_acknowledged_at = null
  where id = p_privacy_request_id
    and status = 'PROCESSING'
    and lease_token = p_lease_token
    and lease_expires_at > now();

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception 'privacy request lease expired while clearing unsafe export';
  end if;

  return jsonb_build_object(
    'found', false,
    'review_required', true,
    'reason', 'connection_scoped_customer_export_not_implemented',
    'shopify_connection_id', v_request.shopify_connection_id
  );
end;
$function$;

revoke all on function henvalt.export_shopify_customer_data_with_lease(uuid,uuid)
  from public, anon, authenticated;
grant execute on function henvalt.export_shopify_customer_data_with_lease(uuid,uuid)
  to service_role;

-- Keep the queue's explicit fail-closed disposition and preserve the exact
-- reason instead of misreporting an unsafe export as "customer not found".
create or replace function henvalt.process_shopify_privacy_queue(
  p_batch_size integer default 5,
  p_lease_seconds integer default 120
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_claim record;
  v_result jsonb;
  v_status text;
  v_error text;
  v_finished boolean;
  v_processed integer := 0;
  v_completed integer := 0;
  v_review_required integer := 0;
  v_failed integer := 0;
  v_found boolean;
  v_matched boolean;
begin
  if p_batch_size is null or p_batch_size < 1 or p_batch_size > 20 then
    raise exception 'batch_size must be between 1 and 20';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 15 or p_lease_seconds > 300 then
    raise exception 'lease_seconds must be between 15 and 300';
  end if;

  for i in 1..p_batch_size loop
    select * into v_claim
    from henvalt.claim_shopify_privacy_request(p_lease_seconds);

    if not found or v_claim.id is null then
      exit;
    end if;

    v_processed := v_processed + 1;
    begin
      if v_claim.topic = 'customers/data_request' then
        v_result := henvalt.export_shopify_customer_data_with_lease(
          v_claim.id, v_claim.lease_token
        );
        v_found := v_result->>'found' = 'true';
        v_finished := henvalt.finish_shopify_privacy_request(
          v_claim.id,
          v_claim.lease_token,
          'REVIEW_REQUIRED',
          case when v_found then 'export_ready_for_secure_merchant_delivery'
            else coalesce(nullif(v_result->>'reason',''), 'customer_record_not_found') end
        );
        if not v_finished then raise exception 'privacy export lease lost'; end if;
        v_review_required := v_review_required + 1;

      elsif v_claim.topic = 'customers/redact' then
        v_result := henvalt.redact_shopify_customer_data_checked_with_lease(
          v_claim.id, v_claim.lease_token
        );
        v_matched := v_result->>'matched' = 'true';
        v_finished := henvalt.finish_shopify_privacy_request(
          v_claim.id,
          v_claim.lease_token,
          case when v_matched then 'COMPLETED' else 'REVIEW_REQUIRED' end,
          case when v_matched then null
            else coalesce(v_result->>'reason', 'customer_record_not_found') end
        );
        if not v_finished then raise exception 'customer redaction lease lost'; end if;
        if v_matched then
          v_completed := v_completed + 1;
        else
          v_review_required := v_review_required + 1;
        end if;

      elsif v_claim.topic = 'shop/redact' then
        v_result := henvalt.redact_shopify_shop_data_with_lease(
          v_claim.id, v_claim.lease_token
        );

        if coalesce((v_result->>'completed')::boolean, false) then
          select r.status into v_status
          from henvalt.shopify_privacy_requests r where r.id=v_claim.id;
          if v_status is distinct from 'COMPLETED' then
            raise exception 'shop redaction completion was not durably recorded';
          end if;
          v_completed := v_completed + 1;
        elsif coalesce((v_result->>'review_required')::boolean, false) then
          v_finished := henvalt.finish_shopify_privacy_request(
            v_claim.id,
            v_claim.lease_token,
            'REVIEW_REQUIRED',
            coalesce(nullif(v_result->>'reason', ''), 'shop_redaction_requires_manual_review')
          );
          if not v_finished then raise exception 'shop redaction review lease lost'; end if;
          v_review_required := v_review_required + 1;
        else
          raise exception 'shop redaction returned neither completion nor review disposition';
        end if;

      else
        v_finished := henvalt.finish_shopify_privacy_request(
          v_claim.id, v_claim.lease_token, 'REVIEW_REQUIRED', 'unsupported_privacy_topic'
        );
        if not v_finished then raise exception 'unsupported-topic lease lost'; end if;
        v_review_required := v_review_required + 1;
      end if;

    exception when others then
      v_error := 'privacy_worker_processing_exception';
      v_finished := henvalt.finish_shopify_privacy_request(
        v_claim.id, v_claim.lease_token, 'FAILED', v_error
      );
      if not v_finished then
        raise exception 'privacy worker could not finalize failed request under its lease';
      end if;
      v_failed := v_failed + 1;
    end;
  end loop;

  return jsonb_build_object(
    'processed', v_processed,
    'completed', v_completed,
    'review_required', v_review_required,
    'failed', v_failed,
    'finished_at', now()
  );
end;
$function$;

revoke all on function henvalt.process_shopify_privacy_queue(integer,integer)
  from public, anon, authenticated;
grant execute on function henvalt.process_shopify_privacy_queue(integer,integer)
  to service_role;

-- Disable the legacy tenant-wide privacy routines. The checked wrappers above
-- deliberately do not call them; disabling them prevents accidental internal
-- use from reintroducing cross-store export or deletion.
create or replace function henvalt.export_shopify_customer_data(
  p_tenant_id uuid,
  p_shopify_customer_id text,
  p_customer_email text default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
begin
  raise exception 'CONNECTION_SCOPED_PRIVACY_EXPORT_NOT_IMPLEMENTED'
    using errcode='0A000';
end;
$function$;

create or replace function henvalt.redact_shopify_customer_data(
  p_tenant_id uuid,
  p_shopify_customer_id text,
  p_customer_email text default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
begin
  raise exception 'CONNECTION_SCOPED_CUSTOMER_REDACTION_NOT_IMPLEMENTED'
    using errcode='0A000';
end;
$function$;

create or replace function henvalt.redact_shopify_shop_data(
  p_privacy_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
begin
  raise exception 'CONNECTION_SCOPED_SHOP_REDACTION_NOT_IMPLEMENTED'
    using errcode='0A000';
end;
$function$;

revoke all on function henvalt.export_shopify_customer_data(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function henvalt.redact_shopify_customer_data(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function henvalt.redact_shopify_shop_data(uuid)
  from public, anon, authenticated, service_role;

commit;
