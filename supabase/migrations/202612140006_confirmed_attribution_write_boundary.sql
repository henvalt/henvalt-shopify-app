-- Defense in depth at the financial write boundaries; no historical promotion.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.confirmed_attribution_evidence(a henvalt.order_attributions)
RETURNS boolean LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
 SELECT EXISTS (
 SELECT 1 FROM henvalt.orders o
 JOIN henvalt.shopify_connections sc ON sc.id=o.shopify_connection_id AND sc.tenant_id=o.tenant_id
 JOIN henvalt.tenants t ON t.id=o.tenant_id
 JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id AND c.shopify_connection_id=sc.id
 JOIN henvalt.canonical_events ce ON ce.id::text=coalesce(o.metadata->>'last_event_id',o.metadata->>'source_event_id')
   AND ce.tenant_id=o.tenant_id AND ce.shopify_connection_id=sc.id
 JOIN henvalt.webhook_events w ON w.id=ce.webhook_event_id AND w.tenant_id=o.tenant_id AND w.shopify_connection_id=sc.id
 JOIN henvalt.opportunities op ON op.id=a.opportunity_id AND op.tenant_id=o.tenant_id AND op.shopify_connection_id=sc.id AND op.customer_id=c.id
 JOIN henvalt.recovery_sequences rs ON rs.id=a.recovery_id AND rs.opportunity_id=op.id AND rs.tenant_id=o.tenant_id AND rs.shopify_connection_id=sc.id
 JOIN henvalt.recovery_interventions ri ON ri.id=a.matched_intervention_id AND ri.sequence_id=rs.id AND ri.opportunity_id=op.id AND ri.tenant_id=o.tenant_id AND ri.shopify_connection_id=sc.id
 JOIN henvalt.tracking_tokens tt ON tt.id::text=a.metadata->>'tracking_token_id' AND tt.tenant_id=o.tenant_id AND tt.intervention_id=ri.id AND tt.token=o.tracking_token
 WHERE a.tenant_id=o.tenant_id AND a.order_id=o.id AND a.shopify_connection_id=sc.id
   AND a.attribution_confidence='CONFIRMED' AND a.tracking_token_matched IS TRUE AND a.attributed_value=o.total_value AND o.total_value>0
   AND o.total_value::text NOT IN ('NaN','Infinity','-Infinity') AND o.currency::text~'^[A-Z]{3}$'
   AND o.financial_status='paid' AND o.cancelled_at IS NULL AND sc.active AND sc.reauth_required_at IS NULL AND t.status='ACTIVE'
   AND coalesce(o.metadata->>'identity_conflict','false')<>'true' AND coalesce(o.metadata->>'synthetic_order','false')<>'true'
   AND ce.source='shopify' AND w.source='shopify' AND w.metadata->>'ingress_hmac_verified'='true'
   AND lower(w.topic) IN ('orders/create','orders/paid','orders/updated') AND lower(w.topic)=lower(ce.event_type)
   AND lower(w.metadata->>'shop_domain')=lower(sc.shop_domain)
   AND coalesce(w.payload->>'test','false')<>'true' AND coalesce(w.metadata->>'test_only','false')<>'true'
   AND coalesce(w.payload->>'id',w.payload->>'order_id')=o.shopify_order_id
   AND coalesce(w.payload#>>'{customer,id}',w.payload->>'customer_id')=c.shopify_customer_id
   AND nullif(w.payload->>'created_at','')::timestamptz=o.ordered_at
   AND lower(w.payload->>'financial_status')='paid'
   AND nullif(coalesce(w.payload->>'current_total_price',w.payload#>>'{current_total_price_set,shop_money,amount}',w.payload->>'total_price',w.payload#>>'{total_price_set,shop_money,amount}'),'')::numeric=o.total_value
   AND coalesce(w.payload#>>'{current_total_price_set,shop_money,currency_code}',w.payload->>'currency',w.payload->>'presentment_currency')=o.currency
   AND coalesce(nullif(w.payload->>'henvalt_tracking_token',''),nullif(w.payload->>'tracking_token',''),
     (regexp_match(coalesce(w.payload->>'landing_site',w.payload->>'landing_site_ref',w.payload#>>'{client_details,landing_page}',''),'[?&]henvalt_token=([0-9a-f]{48})(?:&|$)'))[1])=tt.token
   AND (o.checkout_id IS NULL OR (op.checkout_id=o.checkout_id AND EXISTS(SELECT 1 FROM henvalt.checkouts ck WHERE ck.id=o.checkout_id AND ck.tenant_id=o.tenant_id AND ck.shopify_connection_id=sc.id AND ck.customer_id=c.id
     AND ck.shopify_checkout_id=coalesce(w.payload->>'checkout_id',w.payload#>>'{checkout,id}'))))
   AND tt.created_at<=o.ordered_at AND tt.expires_at>=o.ordered_at
   AND (op.expires_at IS NULL OR op.expires_at>=o.ordered_at)
   AND coalesce(ri.delivered_at,ri.sent_at)<=o.ordered_at
   AND EXISTS(SELECT 1 FROM henvalt.audit_log al WHERE al.tenant_id=o.tenant_id AND al.event_name='recovery_link_clicked' AND al.entity_type='tracking_token' AND al.entity_id=tt.id AND al.created_at>coalesce(ri.sent_at,ri.delivered_at) AND al.created_at<o.ordered_at AND al.created_at>=tt.created_at)
   AND EXISTS(SELECT 1 FROM henvalt.delivery_requests dr WHERE dr.tenant_id=o.tenant_id AND dr.shopify_connection_id=sc.id AND dr.intervention_id=ri.id AND dr.recovery_id=rs.id AND dr.opportunity_id=op.id AND dr.status IN ('ACCEPTED','DELIVERED') AND dr.created_at<=o.ordered_at)
   AND NOT EXISTS(SELECT 1 FROM henvalt.order_attributions other WHERE other.tenant_id=a.tenant_id AND other.id IS DISTINCT FROM a.id AND other.attribution_confidence='CONFIRMED'
     AND (other.metadata->>'tracking_token_id'=tt.id::text OR (other.metadata->>'tracking_token_id' IS NULL AND other.matched_intervention_id=ri.id)))
 );
$fn$;
REVOKE ALL ON FUNCTION henvalt.confirmed_attribution_evidence(henvalt.order_attributions) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION henvalt.enforce_confirmed_attribution_evidence()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
BEGIN
 IF NEW.attribution_confidence='CONFIRMED' THEN
   -- Serialize direct writes and the evaluator on the exact same token row.
   PERFORM 1 FROM henvalt.tracking_tokens tt WHERE tt.id::text=NEW.metadata->>'tracking_token_id' AND tt.tenant_id=NEW.tenant_id FOR UPDATE;
   IF NOT FOUND OR NOT henvalt.confirmed_attribution_evidence(NEW) THEN
     RAISE EXCEPTION 'CONFIRMED_ATTRIBUTION_EVIDENCE_REQUIRED' USING ERRCODE='23514';
   END IF;
 ELSIF coalesce(NEW.attributed_value,0)<>0 THEN
   RAISE EXCEPTION 'NONCONFIRMED_ATTRIBUTION_VALUE_FORBIDDEN' USING ERRCODE='23514';
 END IF;
 IF TG_OP='UPDATE' AND OLD.attribution_confidence='CONFIRMED' AND EXISTS(SELECT 1 FROM henvalt.revenue_ledger rl WHERE rl.attribution_id=OLD.id AND rl.entry_type='RECOVERY' AND rl.attribution_confidence='CONFIRMED')
   AND (NEW.tenant_id,NEW.shopify_connection_id,NEW.order_id,NEW.recovery_id,NEW.opportunity_id,NEW.matched_intervention_id,NEW.attribution_confidence,NEW.attributed_value,NEW.metadata->>'tracking_token_id') IS DISTINCT FROM
       (OLD.tenant_id,OLD.shopify_connection_id,OLD.order_id,OLD.recovery_id,OLD.opportunity_id,OLD.matched_intervention_id,OLD.attribution_confidence,OLD.attributed_value,OLD.metadata->>'tracking_token_id')
 THEN RAISE EXCEPTION 'POSTED_ATTRIBUTION_IMMUTABLE' USING ERRCODE='23514'; END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.enforce_confirmed_attribution_evidence() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_confirmed_attribution_evidence ON henvalt.order_attributions;
CREATE TRIGGER zz_confirmed_attribution_evidence BEFORE INSERT OR UPDATE ON henvalt.order_attributions
 FOR EACH ROW EXECUTE FUNCTION henvalt.enforce_confirmed_attribution_evidence();

CREATE OR REPLACE FUNCTION henvalt.enforce_confirmed_recovery_ledger()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE a henvalt.order_attributions%ROWTYPE;
BEGIN
 IF NEW.entry_type='RECOVERY' AND (NEW.billable OR NEW.attribution_confidence='CONFIRMED') THEN
   SELECT * INTO a FROM henvalt.order_attributions WHERE id=NEW.attribution_id FOR SHARE;
   IF NOT FOUND OR NEW.tenant_id IS DISTINCT FROM a.tenant_id OR NEW.shopify_connection_id IS DISTINCT FROM a.shopify_connection_id
     OR NEW.order_id IS DISTINCT FROM a.order_id OR NEW.opportunity_id IS DISTINCT FROM a.opportunity_id OR NEW.recovery_id IS DISTINCT FROM a.recovery_id
     OR NEW.attribution_confidence::text IS DISTINCT FROM a.attribution_confidence::text OR NEW.amount IS DISTINCT FROM a.attributed_value
     OR NOT EXISTS(SELECT 1 FROM henvalt.orders WHERE id=a.order_id AND tenant_id=a.tenant_id AND currency=NEW.currency)
     OR NOT henvalt.confirmed_attribution_evidence(a)
   THEN RAISE EXCEPTION 'CONFIRMED_LEDGER_EVIDENCE_REQUIRED' USING ERRCODE='23514'; END IF;
 END IF;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.enforce_confirmed_recovery_ledger() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_confirmed_recovery_ledger ON henvalt.revenue_ledger;
CREATE TRIGGER zz_confirmed_recovery_ledger BEFORE INSERT OR UPDATE OF tenant_id,shopify_connection_id,order_id,recovery_id,opportunity_id,attribution_id,entry_type,amount,currency,attribution_confidence,billable
 ON henvalt.revenue_ledger FOR EACH ROW EXECUTE FUNCTION henvalt.enforce_confirmed_recovery_ledger();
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
  v_candidate henvalt.order_attributions%ROWTYPE;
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
        AND al.created_at > coalesce(ri.sent_at,ri.delivered_at)
        AND al.created_at < v_ordered_at
      order by al.created_at asc limit 1
    ) click on true
    where tt.tenant_id = v_tenant_id and tt.token = v_tracking_token
      AND ri.opportunity_id=o.id
      AND v_customer_id IS NOT NULL AND o.customer_id=v_customer_id
      AND (v_checkout_id IS NULL OR o.checkout_id=v_checkout_id)
      AND EXISTS(SELECT 1 FROM henvalt.customers c WHERE c.id=v_customer_id AND c.tenant_id=v_tenant_id AND c.shopify_connection_id=v_connection_id)
      AND (v_checkout_id IS NULL OR EXISTS(SELECT 1 FROM henvalt.checkouts ck WHERE ck.id=v_checkout_id AND ck.tenant_id=v_tenant_id AND ck.shopify_connection_id=v_connection_id AND ck.customer_id=v_customer_id))
      and tt.created_at <= v_ordered_at and tt.expires_at >= v_ordered_at
      and coalesce(ri.delivered_at,ri.sent_at) is not null
      and coalesce(ri.delivered_at,ri.sent_at) <= v_ordered_at
      and (o.expires_at is null or v_ordered_at <= o.expires_at)
      and exists (
        select 1 from henvalt.delivery_requests dr
        where dr.tenant_id = ri.tenant_id
          and dr.shopify_connection_id = v_connection_id
          and dr.intervention_id = ri.id AND dr.recovery_id=rs.id AND dr.opportunity_id=o.id
          and dr.status in ('ACCEPTED','DELIVERED')
          and dr.created_at <= v_ordered_at
      )
    order by coalesce(ri.delivered_at,ri.sent_at) desc,ri.step_number desc
    limit 1;
    IF v_intervention_id IS NOT NULL THEN
      SELECT id INTO v_candidate.id FROM henvalt.order_attributions WHERE tenant_id=v_tenant_id AND order_id=p_order_id;
      v_candidate.tenant_id:=v_tenant_id;
      v_candidate.shopify_connection_id:=v_connection_id;
      v_candidate.order_id:=p_order_id;
      v_candidate.recovery_id:=v_recovery_id;
      v_candidate.opportunity_id:=v_opportunity_id;
      v_candidate.matched_intervention_id:=v_intervention_id;
      v_candidate.attribution_confidence:='CONFIRMED';
      v_candidate.tracking_token_matched:=true;
      v_candidate.attributed_value:=v_total;
      v_candidate.metadata:=jsonb_build_object('tracking_token_id',v_tracking_token_id);
      IF NOT henvalt.confirmed_attribution_evidence(v_candidate) THEN
        v_recovery_id:=NULL; v_opportunity_id:=NULL; v_intervention_id:=NULL;
        v_sent_at:=NULL; v_delivered_at:=NULL; v_click_at:=NULL;
      END IF;
    END IF;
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
COMMIT;
