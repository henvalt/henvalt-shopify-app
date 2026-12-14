-- Extends PR #37's attribution policy and PR #64's connection lineage.
-- Existing replay-fenced worker calls retain their three RPC signatures.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.project_order_from_event(p_event_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,henvalt,pg_temp
AS $fn$
DECLARE
 e henvalt.canonical_events%ROWTYPE; p jsonb; existing henvalt.orders%ROWTYPE;
 order_ref text; result_id uuid; email_ref text; customer_ref text; checkout_ref text; checkout_token text;
 customer_uuid uuid; checkout_uuid uuid; currency_code char(3); total numeric(18,2);
 order_time timestamptz; event_time timestamptz; cancelled timestamptz; landing text; token text; financial text; identity_conflict boolean;
BEGIN
 SELECT * INTO e FROM henvalt.canonical_events WHERE id=p_event_id;
 IF NOT FOUND OR e.source IS DISTINCT FROM 'shopify' OR e.shopify_connection_id IS NULL THEN
   RAISE EXCEPTION 'ORDER_CANONICAL_CONNECTION_REQUIRED' USING ERRCODE='23514';
 END IF;
 SELECT w.payload INTO p FROM henvalt.webhook_events w
 JOIN henvalt.shopify_connections sc ON sc.id=w.shopify_connection_id AND sc.tenant_id=w.tenant_id
 JOIN henvalt.tenants t ON t.id=sc.tenant_id
 WHERE w.id=e.webhook_event_id AND w.tenant_id=e.tenant_id AND w.shopify_connection_id=e.shopify_connection_id
   AND w.source='shopify' AND w.metadata->>'ingress_hmac_verified'='true'
   AND lower(w.topic) IN ('orders/create','orders/paid','orders/updated','orders/cancelled')
   AND lower(w.topic)=lower(e.event_type) AND lower(w.metadata->>'shop_domain')=lower(sc.shop_domain)
   AND sc.active IS TRUE AND sc.reauth_required_at IS NULL AND t.status='ACTIVE'
 FOR SHARE OF sc,t;
 IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_VERIFIED_ACTIVE_RECEIPT_REQUIRED' USING ERRCODE='23514'; END IF;
 order_ref:=nullif(btrim(coalesce(p->>'id',p->>'order_id')),'');
 order_time:=nullif(p->>'created_at','')::timestamptz;
 event_time:=coalesce(nullif(p->>'updated_at','')::timestamptz,order_time);
 cancelled:=nullif(p->>'cancelled_at','')::timestamptz;
 financial:=nullif(p->>'financial_status','');
 IF order_ref IS NULL OR order_time IS NULL OR event_time<order_time THEN
   RAISE EXCEPTION 'ORDER_SIGNED_ID_AND_TIME_REQUIRED' USING ERRCODE='23514';
 END IF;
 total:=nullif(coalesce(p->>'current_total_price',p#>>'{current_total_price_set,shop_money,amount}',p->>'total_price',p#>>'{total_price_set,shop_money,amount}'),'')::numeric;
 IF total IS NOT NULL AND (total<0 OR total::text IN ('NaN','Infinity','-Infinity')) THEN RAISE EXCEPTION 'ORDER_VALUE_INVALID' USING ERRCODE='23514'; END IF;
 IF coalesce(p#>>'{current_total_price_set,shop_money,currency_code}',p->>'currency',p->>'presentment_currency')~'^[A-Z]{3}$' THEN
   currency_code:=coalesce(p#>>'{current_total_price_set,shop_money,currency_code}',p->>'currency',p->>'presentment_currency');
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(e.tenant_id::text||':shopify-order:'||order_ref,0));
 SELECT * INTO existing FROM henvalt.orders o WHERE o.tenant_id=e.tenant_id AND o.shopify_order_id=order_ref FOR UPDATE;
 IF FOUND AND existing.shopify_connection_id IS DISTINCT FROM e.shopify_connection_id THEN RAISE EXCEPTION 'ORDER_EXISTING_CONNECTION_MISMATCH' USING ERRCODE='23514'; END IF;
 IF existing.id IS NOT NULL AND (
   event_time<coalesce(nullif(existing.metadata->>'shopify_updated_at','')::timestamptz,existing.ordered_at)
   OR (event_time=coalesce(nullif(existing.metadata->>'shopify_updated_at','')::timestamptz,existing.ordered_at)
      AND (existing.cancelled_at IS NOT NULL OR (lower(coalesce(existing.financial_status,'')) IN ('paid','refunded','partially_refunded','voided')
        AND lower(coalesce(financial,'')) NOT IN ('paid','refunded','partially_refunded','voided'))))
 ) THEN RETURN existing.id; END IF;
 email_ref:=lower(nullif(btrim(coalesce(p->>'email',p#>>'{customer,email}')),''));
 customer_ref:=coalesce(p#>>'{customer,id}',p->>'customer_id');
 checkout_ref:=coalesce(p->>'checkout_id',p#>>'{checkout,id}');
 checkout_token:=coalesce(p->>'checkout_token',p#>>'{checkout,token}');
 SELECT c.id INTO customer_uuid FROM henvalt.customers c WHERE c.tenant_id=e.tenant_id AND c.shopify_connection_id=e.shopify_connection_id
   AND ((customer_ref IS NOT NULL AND c.shopify_customer_id=customer_ref)
    OR (customer_ref IS NULL AND email_ref IS NOT NULL AND lower(c.email)=email_ref))
 ORDER BY c.created_at DESC,c.id LIMIT 1;
 SELECT ck.id INTO checkout_uuid FROM henvalt.checkouts ck WHERE ck.tenant_id=e.tenant_id AND ck.shopify_connection_id=e.shopify_connection_id AND ck.shopify_checkout_id=checkout_ref LIMIT 1;
 landing:=coalesce(p->>'landing_site',p->>'landing_site_ref',p#>>'{client_details,landing_page}');
 token:=coalesce(nullif(p->>'henvalt_tracking_token',''),nullif(p->>'tracking_token',''),(regexp_match(coalesce(landing,''),'[?&]henvalt_token=([0-9a-f]{48})(?:&|$)'))[1]);
 identity_conflict:= (customer_ref IS NOT NULL AND customer_uuid IS NULL)
    OR (checkout_ref IS NOT NULL AND checkout_uuid IS NULL)
    OR (existing.customer_id IS NOT NULL AND customer_uuid IS NOT NULL AND existing.customer_id<>customer_uuid)
    OR (existing.checkout_id IS NOT NULL AND checkout_uuid IS NOT NULL AND existing.checkout_id<>checkout_uuid)
    OR (existing.tracking_token IS NOT NULL AND token IS NOT NULL AND existing.tracking_token<>token);
 IF existing.id IS NOT NULL THEN
   UPDATE henvalt.orders o SET customer_id=coalesce(customer_uuid,o.customer_id),checkout_id=coalesce(checkout_uuid,o.checkout_id),
    order_number=coalesce(p->>'order_number',o.order_number),total_value=coalesce(total,o.total_value),currency=coalesce(currency_code,o.currency),
    financial_status=coalesce(financial,o.financial_status),fulfillment_status=coalesce(p->>'fulfillment_status',o.fulfillment_status),
    cancelled_at=coalesce(cancelled,o.cancelled_at),tracking_token=coalesce(o.tracking_token,token),
    metadata=coalesce(o.metadata,'{}')||jsonb_build_object('checkout_token',checkout_token,'henvalt_tracking_token',token,
      'landing_site',landing,'last_event_id',p_event_id,'shopify_updated_at',event_time,
      'identity_conflict',identity_conflict OR coalesce(o.metadata->>'identity_conflict','false')='true',
      'synthetic_order',coalesce(o.metadata->>'synthetic_order','false')='true' OR coalesce(p->>'test','false')='true'),
    updated_at=now() WHERE o.id=existing.id;
   RETURN existing.id;
 END IF;
 INSERT INTO henvalt.orders(tenant_id,shopify_connection_id,customer_id,checkout_id,shopify_order_id,order_number,total_value,currency,
  financial_status,fulfillment_status,ordered_at,cancelled_at,tracking_token,metadata)
 VALUES(e.tenant_id,e.shopify_connection_id,customer_uuid,checkout_uuid,order_ref,p->>'order_number',coalesce(total,0),currency_code,
  financial,p->>'fulfillment_status',order_time,cancelled,token,
  jsonb_build_object('checkout_token',checkout_token,'henvalt_tracking_token',token,'landing_site',landing,
   'source_event_id',p_event_id,'shopify_updated_at',event_time,'identity_conflict',identity_conflict,'synthetic_order',coalesce(p->>'test','false')='true'))
 RETURNING id INTO result_id;
 RETURN result_id;
END;
$fn$;
create or replace function henvalt.evaluate_order_attribution(p_order_id uuid)
returns uuid
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_tenant_id uuid;
  v_connection_id uuid;
  v_customer_id uuid;
  v_checkout_id uuid;
  v_tracking_token text;
  v_tracking_token_id uuid;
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
  v_order henvalt.orders%ROWTYPE;
  v_verified boolean;
begin
  SELECT * INTO v_order FROM henvalt.orders WHERE id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
  select tenant_id, shopify_connection_id, customer_id, checkout_id,
         tracking_token, total_value, currency, ordered_at
    into v_tenant_id, v_connection_id, v_customer_id, v_checkout_id,
         v_tracking_token, v_total, v_currency, v_ordered_at
  from henvalt.orders
  where id = p_order_id;

  if v_tenant_id is null then raise exception 'Order not found'; end if;
  SELECT oa.id INTO v_existing FROM henvalt.order_attributions oa
  JOIN henvalt.revenue_ledger rl ON rl.attribution_id=oa.id AND rl.tenant_id=oa.tenant_id
    AND rl.order_id=oa.order_id AND rl.entry_type='RECOVERY' AND rl.attribution_confidence='CONFIRMED'
    AND rl.shopify_connection_id=oa.shopify_connection_id
  WHERE oa.order_id=p_order_id AND oa.tenant_id=v_tenant_id AND oa.attribution_confidence='CONFIRMED';
  IF FOUND THEN RETURN v_existing; END IF;
  v_existing:=NULL;
  SELECT EXISTS (
    SELECT 1 FROM henvalt.canonical_events ce
    JOIN henvalt.webhook_events w ON w.id=ce.webhook_event_id AND w.tenant_id=ce.tenant_id
      AND w.shopify_connection_id=ce.shopify_connection_id
    JOIN henvalt.shopify_connections sc ON sc.id=ce.shopify_connection_id AND sc.tenant_id=ce.tenant_id
    JOIN henvalt.tenants t ON t.id=sc.tenant_id
    WHERE ce.id::text=coalesce(v_order.metadata->>'last_event_id',v_order.metadata->>'source_event_id')
      AND ce.tenant_id=v_tenant_id AND ce.shopify_connection_id=v_connection_id
      AND ce.source='shopify' AND w.source='shopify' AND w.metadata->>'ingress_hmac_verified'='true'
      AND lower(w.topic) IN ('orders/create','orders/paid','orders/updated','orders/cancelled')
      AND lower(w.metadata->>'shop_domain')=lower(sc.shop_domain)
      AND coalesce(w.payload->>'id',w.payload->>'order_id')=v_order.shopify_order_id
      AND sc.active IS TRUE AND sc.reauth_required_at IS NULL AND t.status='ACTIVE'
      AND coalesce(w.payload->>'test','false')<>'true'
      AND coalesce(v_order.metadata->>'synthetic_order','false')<>'true'
      AND coalesce(v_order.metadata->>'identity_conflict','false')<>'true'
      AND coalesce(w.metadata->>'test_only','false')<>'true'
  ) INTO v_verified;
  IF NOT v_verified OR lower(coalesce(v_order.financial_status,''))<>'paid'
    OR v_order.cancelled_at IS NOT NULL OR v_ordered_at IS NULL OR v_total IS NULL OR v_total<=0
    OR v_total::text IN ('NaN','Infinity','-Infinity') OR v_currency IS NULL OR btrim(v_currency)!~'^[A-Z]{3}$' THEN
    v_connection_id:=NULL; v_method:='unverified_or_unpaid_order';
  END IF;
  -- Serialize token consumption; the same token cannot confirm two orders.
  IF v_connection_id IS NOT NULL AND nullif(btrim(v_tracking_token),'') IS NOT NULL THEN
    SELECT tt.id INTO v_tracking_token_id FROM henvalt.tracking_tokens tt WHERE tt.tenant_id=v_tenant_id AND tt.token=v_tracking_token FOR UPDATE;
    IF v_tracking_token_id IS NULL OR EXISTS(SELECT 1 FROM henvalt.order_attributions oa
      JOIN henvalt.orders ord ON ord.id=oa.order_id AND ord.tenant_id=oa.tenant_id
      JOIN henvalt.tracking_tokens tt ON tt.id=v_tracking_token_id AND tt.tenant_id=oa.tenant_id
      WHERE oa.tenant_id=v_tenant_id AND oa.order_id<>p_order_id AND oa.shopify_connection_id=v_connection_id
      AND oa.attribution_confidence='CONFIRMED'
      AND (oa.metadata->>'tracking_token_id'=v_tracking_token_id::text OR
        (oa.metadata->>'tracking_token_id' IS NULL AND (ord.tracking_token=v_tracking_token OR oa.matched_intervention_id=tt.intervention_id)))) THEN
      v_tracking_token:=NULL; v_tracking_token_id:=NULL;
    END IF;
  END IF;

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
      AND ri.opportunity_id=o.id
      AND ((v_checkout_id IS NOT NULL AND o.checkout_id=v_checkout_id)
        OR (v_customer_id IS NOT NULL AND o.customer_id=v_customer_id))
      AND (v_customer_id IS NULL OR o.customer_id=v_customer_id)
      AND click.created_at>=coalesce(ri.sent_at,ri.delivered_at)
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
    set shopify_connection_id=v_order.shopify_connection_id,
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
          'tracking_token_id',case when v_tracking_match then v_tracking_token_id else null end,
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
    v_tenant_id,v_order.shopify_connection_id,p_order_id,v_recovery_id,v_opportunity_id,
    v_intervention_id,v_confidence,v_method,v_tracking_match,v_checkout_match,
    false,v_customer_match,
    case when v_confidence='CONFIRMED' and v_connection_id is not null
         then coalesce(v_total,0) else 0 end,
    now(),
    jsonb_build_object(
      'engine_version','17.1','method',v_method,
          'tracking_token_id',case when v_tracking_match then v_tracking_token_id else null end,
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
CREATE OR REPLACE FUNCTION henvalt.post_recovery_to_ledger(p_attribution_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_tenant_id uuid;
  v_order_id uuid;
  v_recovery_id uuid;
  v_opportunity_id uuid;
  v_confidence text;
  v_amount numeric(18,2);
  v_currency char(3);
  v_financial_status text;
  v_cancelled_at timestamptz;
  v_existing_id uuid;
  v_existing_confidence text;
  v_existing_billable boolean;
  v_ledger_id uuid;
  v_connection uuid;
BEGIN
  -- Serialize attribution promotion and ledger creation for the order.
  SELECT
    oa.tenant_id,
    oa.shopify_connection_id,
    oa.order_id,
    oa.recovery_id,
    oa.opportunity_id,
    oa.attribution_confidence::text,
    oa.attributed_value,
    o.currency,
    o.financial_status,
    o.cancelled_at
  INTO
    v_tenant_id,
    v_connection,
    v_order_id,
    v_recovery_id,
    v_opportunity_id,
    v_confidence,
    v_amount,
    v_currency,
    v_financial_status,
    v_cancelled_at
  FROM henvalt.order_attributions oa
  JOIN henvalt.orders o
    ON o.id = oa.order_id
   AND o.tenant_id = oa.tenant_id
  WHERE oa.id = p_attribution_id
  FOR UPDATE OF oa, o;

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Attribution not found';
  END IF;

  -- Recovery revenue is posted only for paid, non-cancelled orders.
  IF lower(COALESCE(v_financial_status, '')) <> 'paid'
     OR v_cancelled_at IS NOT NULL THEN
    RETURN NULL;
  END IF;

  -- Customer-only POSSIBLE matches are diagnostic, never ledger revenue.
  IF v_confidence IS DISTINCT FROM 'CONFIRMED' OR v_connection IS NULL
    OR NOT EXISTS(SELECT 1 FROM henvalt.order_attributions oa WHERE oa.id=p_attribution_id
      AND oa.shopify_connection_id=henvalt.reporting_attribution_connection(oa.tenant_id,oa.order_id,oa.opportunity_id,oa.recovery_id,oa.matched_intervention_id))
    OR NOT EXISTS(SELECT 1 FROM henvalt.shopify_connections sc WHERE sc.id=v_connection AND sc.tenant_id=v_tenant_id AND sc.active)
  THEN
    RETURN NULL;
  END IF;

  IF v_amount IS NULL OR v_amount <= 0 OR v_amount::text IN ('NaN','Infinity','-Infinity') THEN
    RETURN NULL;
  END IF;

  SELECT
    rl.id,
    rl.attribution_confidence::text,
    rl.billable
  INTO
    v_existing_id,
    v_existing_confidence,
    v_existing_billable
  FROM henvalt.revenue_ledger rl
  WHERE rl.tenant_id = v_tenant_id
    AND rl.order_id = v_order_id
    AND rl.entry_type = 'RECOVERY'
  FOR UPDATE;

  IF v_existing_id IS NOT NULL THEN
    IF NOT EXISTS(SELECT 1 FROM henvalt.revenue_ledger rl WHERE rl.id=v_existing_id AND rl.shopify_connection_id=v_connection) THEN RETURN NULL; END IF;
    -- Confidence is monotonic: a later weaker evaluation cannot erase
    -- a previously proven click-through recovery.
    IF v_confidence = 'CONFIRMED'
       AND (v_existing_confidence IS DISTINCT FROM 'CONFIRMED'
            OR v_existing_billable IS NOT TRUE) THEN
      UPDATE henvalt.revenue_ledger
         SET recovery_id = COALESCE(v_recovery_id, recovery_id),
             opportunity_id = COALESCE(v_opportunity_id, opportunity_id),
             attribution_id = p_attribution_id,
             amount = v_amount,
             currency = v_currency,
             attribution_confidence = 'CONFIRMED',
             billable = true,
             metadata = COALESCE(metadata, '{}'::jsonb) ||
               jsonb_build_object(
                 'attribution_promoted_at', now(),
                 'attribution_upgrade_from', v_existing_confidence::text,
                 'attribution_upgrade_to', 'CONFIRMED'
               )
       WHERE id = v_existing_id
         AND tenant_id = v_tenant_id
         AND order_id = v_order_id
         AND entry_type = 'RECOVERY';
    END IF;

    RETURN v_existing_id;
  END IF;

  INSERT INTO henvalt.revenue_ledger (
    tenant_id,
    shopify_connection_id,
    order_id,
    recovery_id,
    opportunity_id,
    attribution_id,
    entry_type,
    amount,
    currency,
    attribution_confidence,
    billable,
    billing_status,
    metadata
  ) VALUES (
    v_tenant_id,
    v_connection,
    v_order_id,
    v_recovery_id,
    v_opportunity_id,
    p_attribution_id,
    'RECOVERY',
    v_amount,
    v_currency,
    v_confidence::henvalt.attribution_confidence,
    v_confidence = 'CONFIRMED',
    'PENDING',
    jsonb_build_object(
      'source', 'order_attribution',
      'attribution_id', p_attribution_id,
      'attribution_confidence', v_confidence::text
    )
  )
  ON CONFLICT (tenant_id, order_id)
    WHERE entry_type = 'RECOVERY'
  DO NOTHING
  RETURNING id INTO v_ledger_id;

  IF v_ledger_id IS NOT NULL THEN
    RETURN v_ledger_id;
  END IF;

  -- A concurrent insert won the unique order/recovery key. Re-read under
  -- lock and apply the same monotonic promotion rule.
  SELECT rl.id, rl.attribution_confidence::text, rl.billable
    INTO v_existing_id, v_existing_confidence, v_existing_billable
    FROM henvalt.revenue_ledger rl
   WHERE rl.tenant_id = v_tenant_id
     AND rl.order_id = v_order_id
     AND rl.entry_type = 'RECOVERY'
   FOR UPDATE;

  IF v_existing_id IS NULL THEN
    RAISE EXCEPTION 'Recovery ledger upsert did not produce a row';
  END IF;

  IF v_confidence = 'CONFIRMED'
     AND (v_existing_confidence IS DISTINCT FROM 'CONFIRMED'
          OR v_existing_billable IS NOT TRUE) THEN
    UPDATE henvalt.revenue_ledger
       SET recovery_id = COALESCE(v_recovery_id, recovery_id),
           opportunity_id = COALESCE(v_opportunity_id, opportunity_id),
           attribution_id = p_attribution_id,
           amount = v_amount,
           currency = v_currency,
           attribution_confidence = 'CONFIRMED',
           billable = true,
           metadata = COALESCE(metadata, '{}'::jsonb) ||
             jsonb_build_object(
               'attribution_promoted_at', now(),
               'attribution_upgrade_from', v_existing_confidence::text,
               'attribution_upgrade_to', 'CONFIRMED'
             )
     WHERE id = v_existing_id
       AND tenant_id = v_tenant_id
       AND order_id = v_order_id
       AND entry_type = 'RECOVERY';
  END IF;

  RETURN v_existing_id;
END;
$function$;
REVOKE ALL ON FUNCTION henvalt.project_order_from_event(uuid),henvalt.evaluate_order_attribution(uuid),henvalt.post_recovery_to_ledger(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.project_order_from_event(uuid),henvalt.evaluate_order_attribution(uuid),henvalt.post_recovery_to_ledger(uuid) TO service_role;
COMMIT;
