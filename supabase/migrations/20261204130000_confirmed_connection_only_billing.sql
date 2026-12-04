-- Tighten the V1 billing invariant and explicitly preserve fail-closed privacy redaction.
-- Candidate migration only. Apply after the connection-lineage and privacy lease migrations.
begin;

-- Only click-confirmed, connection-scoped attribution is billable.
-- Correct existing rows before adding the invariant; preserve their identity/confidence
-- and annotate the accounting exclusion rather than guessing a store.
update henvalt.order_attributions
set attributed_value = 0,
    metadata = coalesce(metadata, '{}'::jsonb)
      || jsonb_build_object(
        'billing_excluded_at', now(),
        'billing_exclusion_reason',
          case
            when shopify_connection_id is null then 'historical_unscoped_attribution'
            when attribution_confidence is distinct from 'CONFIRMED' then 'non_confirmed_attribution'
            else 'non_billable_attribution'
          end
      )
where coalesce(attributed_value, 0) <> 0
  and (
    shopify_connection_id is null
    or attribution_confidence is distinct from 'CONFIRMED'
  );

-- A direct service-role insert/update cannot bypass the evaluator's billing rules.
do $constraint$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'henvalt.order_attributions'::regclass
      and conname = 'order_attributions_billable_requires_confirmed_connection'
  ) then
    alter table henvalt.order_attributions
      add constraint order_attributions_billable_requires_confirmed_connection
      check (
        coalesce(attributed_value, 0) = 0
        or (
          shopify_connection_id is not null
          and attribution_confidence = 'CONFIRMED'
        )
      );
  end if;
end;
$constraint$;

-- Replace both evaluator assignments. PROBABLE/POSSIBLE/UNATTRIBUTED are
-- diagnostic states only and never enter the performance-fee billing base.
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

  if v_tenant_id is null then raise exception 'Order not found'; end if;
  if v_connection_id is null then v_method := 'unscoped_order_no_billable_attribution'; end if;

  if v_connection_id is not null
     and nullif(btrim(v_tracking_token), '') is not null then
    select rs.id, o.id, ri.id, ri.sent_at, ri.delivered_at, click.created_at
      into v_recovery_id, v_opportunity_id, v_intervention_id,
           v_sent_at, v_delivered_at, v_click_at
    from henvalt.tracking_tokens tt
    join henvalt.recovery_interventions ri
      on ri.id = tt.intervention_id and ri.tenant_id = tt.tenant_id
     and ri.shopify_connection_id = v_connection_id
    join henvalt.recovery_sequences rs
      on rs.id = ri.sequence_id and rs.tenant_id = ri.tenant_id
     and rs.shopify_connection_id = v_connection_id
    join henvalt.opportunities o
      on o.id = rs.opportunity_id and o.tenant_id = rs.tenant_id
     and o.shopify_connection_id = v_connection_id
    join lateral (
      select al.created_at from henvalt.audit_log al
      where al.tenant_id = tt.tenant_id
        and al.event_name = 'recovery_link_clicked'
        and al.entity_type = 'tracking_token' and al.entity_id = tt.id
        and al.created_at <= v_ordered_at
      order by al.created_at asc limit 1
    ) click on true
    where tt.tenant_id = v_tenant_id and tt.token = v_tracking_token
      and tt.created_at <= v_ordered_at and tt.expires_at >= v_ordered_at
      and coalesce(ri.delivered_at,ri.sent_at) is not null
      and coalesce(ri.delivered_at,ri.sent_at) <= v_ordered_at
      and (o.expires_at is null or v_ordered_at <= o.expires_at)
      and exists (
        select 1 from henvalt.delivery_requests dr
        where dr.tenant_id = ri.tenant_id
          and dr.shopify_connection_id = v_connection_id
          and dr.intervention_id = ri.id
          and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at <= v_ordered_at
      )
    order by coalesce(ri.delivered_at,ri.sent_at) desc,ri.step_number desc
    limit 1;
    if v_intervention_id is not null then
      v_tracking_match := true;
      v_confidence := 'CONFIRMED';
      v_method := 'tracking_token+recorded_click+provider_acceptance';
    end if;
  end if;

  if v_connection_id is not null and not v_tracking_match and v_checkout_id is not null then
    select rs.id,o.id,ri.id,ri.sent_at,ri.delivered_at
      into v_recovery_id,v_opportunity_id,v_intervention_id,v_sent_at,v_delivered_at
    from henvalt.opportunities o
    join henvalt.recovery_sequences rs
      on rs.opportunity_id=o.id and rs.tenant_id=o.tenant_id
     and rs.shopify_connection_id=v_connection_id
    join henvalt.recovery_interventions ri
      on ri.sequence_id=rs.id and ri.tenant_id=rs.tenant_id
     and ri.shopify_connection_id=v_connection_id
    where o.tenant_id=v_tenant_id and o.shopify_connection_id=v_connection_id
      and o.checkout_id=v_checkout_id
      and coalesce(ri.delivered_at,ri.sent_at) is not null
      and coalesce(ri.delivered_at,ri.sent_at)<=v_ordered_at
      and (o.expires_at is null or v_ordered_at<=o.expires_at)
      and exists (
        select 1 from henvalt.delivery_requests dr
        where dr.tenant_id=ri.tenant_id and dr.shopify_connection_id=v_connection_id
          and dr.intervention_id=ri.id and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at<=v_ordered_at
      )
    order by coalesce(ri.delivered_at,ri.sent_at) desc,ri.step_number desc
    limit 1;
    if v_intervention_id is not null then
      v_checkout_match:=true; v_confidence:='PROBABLE';
      v_method:='checkout_match+provider_acceptance';
    end if;
  end if;

  if v_connection_id is not null and v_confidence='UNATTRIBUTED' and v_customer_id is not null then
    select rs.id,o.id,ri.id,ri.sent_at,ri.delivered_at
      into v_recovery_id,v_opportunity_id,v_intervention_id,v_sent_at,v_delivered_at
    from henvalt.opportunities o
    join henvalt.recovery_sequences rs
      on rs.opportunity_id=o.id and rs.tenant_id=o.tenant_id
     and rs.shopify_connection_id=v_connection_id
    join henvalt.recovery_interventions ri
      on ri.sequence_id=rs.id and ri.tenant_id=rs.tenant_id
     and ri.shopify_connection_id=v_connection_id
    where o.tenant_id=v_tenant_id and o.shopify_connection_id=v_connection_id
      and o.customer_id=v_customer_id
      and coalesce(ri.delivered_at,ri.sent_at) is not null
      and coalesce(ri.delivered_at,ri.sent_at)<=v_ordered_at
      and (o.expires_at is null or v_ordered_at<=o.expires_at)
      and exists (
        select 1 from henvalt.delivery_requests dr
        where dr.tenant_id=ri.tenant_id and dr.shopify_connection_id=v_connection_id
          and dr.intervention_id=ri.id and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at<=v_ordered_at
      )
    order by coalesce(ri.delivered_at,ri.sent_at) desc,ri.step_number desc
    limit 1;
    if v_intervention_id is not null then
      v_customer_match:=true; v_confidence:='POSSIBLE';
      v_method:='customer_match_only_non_billable';
    end if;
  end if;

  select id into v_existing from henvalt.order_attributions
  where tenant_id=v_tenant_id and order_id=p_order_id limit 1;

  if v_existing is not null then
    update henvalt.order_attributions
    set shopify_connection_id=v_connection_id,
        recovery_id=v_recovery_id, opportunity_id=v_opportunity_id,
        matched_intervention_id=v_intervention_id,
        attribution_confidence=v_confidence, attribution_method=v_method,
        tracking_token_matched=v_tracking_match, checkout_matched=v_checkout_match,
        cart_matched=false, customer_matched=v_customer_match,
        attributed_value=case when v_confidence='CONFIRMED' and v_connection_id is not null
                             then coalesce(v_total,0) else 0 end,
        evaluated_at=now(),
        metadata=jsonb_build_object(
          'engine_version','17.1','method',v_method,
          'shopify_connection_id',v_connection_id,'connection_scope_enforced',true,
          'order_ordered_at',v_ordered_at,'intervention_sent_at',v_sent_at,
          'intervention_delivered_at',v_delivered_at,'tracking_click_at',v_click_at,
          'causality_requires_pre_order_delivery',true,
          'billable_requires_confirmed_connection',true
        )
    where id=v_existing;
    return v_existing;
  end if;

  insert into henvalt.order_attributions(
    tenant_id,shopify_connection_id,order_id,recovery_id,opportunity_id,
    matched_intervention_id,attribution_confidence,attribution_method,
    tracking_token_matched,checkout_matched,cart_matched,customer_matched,
    attributed_value,evaluated_at,metadata
  ) values (
    v_tenant_id,v_connection_id,p_order_id,v_recovery_id,v_opportunity_id,
    v_intervention_id,v_confidence,v_method,v_tracking_match,v_checkout_match,
    false,v_customer_match,
    case when v_confidence='CONFIRMED' and v_connection_id is not null
         then coalesce(v_total,0) else 0 end,
    now(),
    jsonb_build_object(
      'engine_version','17.1','method',v_method,
      'shopify_connection_id',v_connection_id,'connection_scope_enforced',true,
      'order_ordered_at',v_ordered_at,'intervention_sent_at',v_sent_at,
      'intervention_delivered_at',v_delivered_at,'tracking_click_at',v_click_at,
      'causality_requires_pre_order_delivery',true,
      'billable_requires_confirmed_connection',true
    )
  ) returning id into v_existing;
  return v_existing;
end;
$function$;

revoke all on function henvalt.evaluate_order_attribution(uuid)
  from public, anon, authenticated;
grant execute on function henvalt.evaluate_order_attribution(uuid)
  to service_role;

-- Reassert the queue's exact leased wrapper boundaries in this migration.
-- These intentionally perform NO deletion until every affected data table has
-- authoritative connection lineage. A request remains review-required, never
-- silently completed, even when a connection ID is present.
create or replace function henvalt.redact_shopify_customer_data_checked_with_lease(
  p_privacy_request_id uuid, p_lease_token uuid
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare v_request henvalt.shopify_privacy_requests%rowtype;
begin
  if p_privacy_request_id is null or p_lease_token is null then
    raise exception 'privacy request id and lease token are required';
  end if;
  select * into v_request from henvalt.shopify_privacy_requests
  where id=p_privacy_request_id for update;
  if not found or v_request.topic<>'customers/redact'
     or v_request.status<>'PROCESSING'
     or v_request.lease_token is distinct from p_lease_token
     or v_request.lease_expires_at is null or v_request.lease_expires_at<=now() then
    raise exception 'privacy request lease is not current';
  end if;
  if v_request.shopify_connection_id is null then
    return jsonb_build_object('matched',false,'review_required',true,
      'reason','privacy_request_connection_unresolved');
  end if;
  return jsonb_build_object('matched',false,'review_required',true,
    'reason','connection_scoped_customer_redaction_not_implemented');
end;
$function$;

create or replace function henvalt.redact_shopify_shop_data_with_lease(
  p_privacy_request_id uuid, p_lease_token uuid
) returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare v_request henvalt.shopify_privacy_requests%rowtype;
begin
  if p_privacy_request_id is null or p_lease_token is null then
    raise exception 'privacy request id and lease token are required';
  end if;
  select * into v_request from henvalt.shopify_privacy_requests
  where id=p_privacy_request_id for update;
  if not found or v_request.topic<>'shop/redact'
     or v_request.status<>'PROCESSING'
     or v_request.lease_token is distinct from p_lease_token
     or v_request.lease_expires_at is null or v_request.lease_expires_at<=now() then
    raise exception 'privacy request lease is not current';
  end if;
  if v_request.shopify_connection_id is null then
    return jsonb_build_object('completed',false,'review_required',true,
      'reason','privacy_request_connection_unresolved');
  end if;
  return jsonb_build_object('completed',false,'review_required',true,
    'reason','connection_scoped_shop_redaction_not_implemented');
end;
$function$;

revoke all on function henvalt.redact_shopify_customer_data_checked_with_lease(uuid,uuid)
  from public, anon, authenticated;
revoke all on function henvalt.redact_shopify_shop_data_with_lease(uuid,uuid)
  from public, anon, authenticated;
grant execute on function henvalt.redact_shopify_customer_data_checked_with_lease(uuid,uuid)
  to service_role;
grant execute on function henvalt.redact_shopify_shop_data_with_lease(uuid,uuid)
  to service_role;

commit;
