-- Candidate only: requires PR #35/#37 attribution and operational connection lineage.
-- Ownership is never inferred from tenant membership, active shop, or mutable metadata.
BEGIN;
ALTER TABLE henvalt.revenue_ledger ADD COLUMN IF NOT EXISTS shopify_connection_id uuid;
DO $constraints$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
    WHERE conrelid='henvalt.revenue_ledger'::regclass AND conname='revenue_ledger_shopify_connection_id_fkey') THEN
    ALTER TABLE henvalt.revenue_ledger ADD CONSTRAINT revenue_ledger_shopify_connection_id_fkey
      FOREIGN KEY (shopify_connection_id) REFERENCES henvalt.shopify_connections(id) ON DELETE RESTRICT;
  END IF;
END;
$constraints$;
CREATE INDEX IF NOT EXISTS revenue_ledger_connection_reporting_idx
 ON henvalt.revenue_ledger(shopify_connection_id,tenant_id,created_at) WHERE shopify_connection_id IS NOT NULL;

-- Internal lineage proof: all recovery parents must agree with the order's connection.
CREATE OR REPLACE FUNCTION henvalt.reporting_attribution_connection(
 p_tenant uuid,p_order uuid,p_opportunity uuid,p_recovery uuid,p_intervention uuid
) RETURNS uuid LANGUAGE sql STABLE SECURITY INVOKER
SET search_path=pg_catalog,henvalt,pg_temp
AS $fn$
 SELECT ord.shopify_connection_id FROM henvalt.orders ord
 JOIN henvalt.shopify_connections sc ON sc.id=ord.shopify_connection_id AND sc.tenant_id=ord.tenant_id
 JOIN henvalt.opportunities op ON op.id=p_opportunity AND op.tenant_id=ord.tenant_id AND op.shopify_connection_id=sc.id
 JOIN henvalt.recovery_sequences rs ON rs.id=p_recovery AND rs.tenant_id=ord.tenant_id AND rs.shopify_connection_id=sc.id AND rs.opportunity_id=op.id
 JOIN henvalt.recovery_interventions ri ON ri.id=p_intervention AND ri.tenant_id=ord.tenant_id AND ri.shopify_connection_id=sc.id AND ri.opportunity_id=op.id AND ri.sequence_id=rs.id
 WHERE ord.id=p_order AND ord.tenant_id=p_tenant
$fn$;
REVOKE ALL ON FUNCTION henvalt.reporting_attribution_connection(uuid,uuid,uuid,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Preserve all accounting values; only fill identities proven by complete lineage.
UPDATE henvalt.order_attributions oa SET shopify_connection_id=henvalt.reporting_attribution_connection(
 oa.tenant_id,oa.order_id,oa.opportunity_id,oa.recovery_id,oa.matched_intervention_id)
WHERE oa.shopify_connection_id IS NULL AND henvalt.reporting_attribution_connection(
 oa.tenant_id,oa.order_id,oa.opportunity_id,oa.recovery_id,oa.matched_intervention_id) IS NOT NULL;

CREATE OR REPLACE FUNCTION henvalt.reporting_ledger_connection(
 p_tenant uuid,p_order uuid,p_opportunity uuid,p_recovery uuid,p_attribution uuid
) RETURNS uuid LANGUAGE sql STABLE SECURITY INVOKER
SET search_path=pg_catalog,henvalt,pg_temp
AS $fn$
 SELECT oa.shopify_connection_id FROM henvalt.order_attributions oa
 WHERE oa.id=p_attribution AND oa.tenant_id=p_tenant
 AND oa.order_id=p_order AND oa.opportunity_id=p_opportunity AND oa.recovery_id=p_recovery
 AND oa.shopify_connection_id=henvalt.reporting_attribution_connection(
 oa.tenant_id,oa.order_id,oa.opportunity_id,oa.recovery_id,oa.matched_intervention_id)
$fn$;
REVOKE ALL ON FUNCTION henvalt.reporting_ledger_connection(uuid,uuid,uuid,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

UPDATE henvalt.revenue_ledger rl SET shopify_connection_id=henvalt.reporting_ledger_connection(
 rl.tenant_id,rl.order_id,rl.opportunity_id,rl.recovery_id,rl.attribution_id)
WHERE rl.shopify_connection_id IS NULL AND henvalt.reporting_ledger_connection(
 rl.tenant_id,rl.order_id,rl.opportunity_id,rl.recovery_id,rl.attribution_id) IS NOT NULL;

-- Keep historical identity on privacy FK nullification; incomplete rows are excluded
-- by the reporting proof. New billable writes must prove exact ownership.
CREATE OR REPLACE FUNCTION henvalt.capture_revenue_ledger_connection_scope()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,henvalt,pg_temp
AS $fn$
DECLARE v_connection uuid;
BEGIN
 v_connection:=henvalt.reporting_ledger_connection(NEW.tenant_id,NEW.order_id,NEW.opportunity_id,NEW.recovery_id,NEW.attribution_id);
 IF TG_OP='UPDATE' THEN
   IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id OR (OLD.shopify_connection_id IS NOT NULL AND NEW.shopify_connection_id IS DISTINCT FROM OLD.shopify_connection_id) THEN
     RAISE EXCEPTION 'LEDGER_CONNECTION_IDENTITY_IMMUTABLE' USING ERRCODE='23514';
   END IF;
   IF v_connection IS NULL
      AND (NEW.order_id IS NULL OR NEW.opportunity_id IS NULL OR NEW.recovery_id IS NULL OR NEW.attribution_id IS NULL)
      AND (NEW.order_id IS NULL OR NEW.order_id IS NOT DISTINCT FROM OLD.order_id)
      AND (NEW.opportunity_id IS NULL OR NEW.opportunity_id IS NOT DISTINCT FROM OLD.opportunity_id)
      AND (NEW.recovery_id IS NULL OR NEW.recovery_id IS NOT DISTINCT FROM OLD.recovery_id)
      AND (NEW.attribution_id IS NULL OR NEW.attribution_id IS NOT DISTINCT FROM OLD.attribution_id)
      AND NEW.billable IS NOT DISTINCT FROM OLD.billable
      AND NEW.shopify_connection_id IS NOT DISTINCT FROM OLD.shopify_connection_id THEN
     RETURN NEW;
   END IF;
 END IF;
 IF NEW.shopify_connection_id IS NOT NULL AND NEW.shopify_connection_id IS DISTINCT FROM v_connection THEN
   RAISE EXCEPTION 'LEDGER_CONNECTION_PARENT_MISMATCH' USING ERRCODE='23514';
 END IF;
 IF NEW.billable IS TRUE AND v_connection IS NULL THEN
   RAISE EXCEPTION 'BILLABLE_LEDGER_CONNECTION_REQUIRED' USING ERRCODE='23514';
 END IF;
 NEW.shopify_connection_id:=v_connection;
 RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.capture_revenue_ledger_connection_scope() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS trg_capture_revenue_ledger_connection_scope ON henvalt.revenue_ledger;
CREATE TRIGGER trg_capture_revenue_ledger_connection_scope
 BEFORE INSERT OR UPDATE OF tenant_id,order_id,opportunity_id,recovery_id,attribution_id,shopify_connection_id,billable
 ON henvalt.revenue_ledger FOR EACH ROW EXECUTE FUNCTION henvalt.capture_revenue_ledger_connection_scope();

CREATE OR REPLACE FUNCTION henvalt.control_plane_dashboard_summary(p_shop_domain text, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_shop text := lower(trim(p_shop_domain));
  v_conn henvalt.shopify_connections%rowtype;
  v_tenant henvalt.tenants%rowtype;
  v_opportunities bigint;
  v_messages bigint;
  v_recovered bigint;
  v_revenue numeric;
  v_currency text;
  v_activity jsonb;
  v_by_event jsonb;
  v_ledger jsonb;
BEGIN
  SELECT * INTO v_conn
  FROM henvalt.shopify_connections
  WHERE shop_domain = v_shop AND active = true
  LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('linked', false); END IF;

  SELECT * INTO v_tenant
  FROM henvalt.tenants
  WHERE id = v_conn.tenant_id AND status = 'ACTIVE';
  IF NOT FOUND THEN RETURN jsonb_build_object('linked', false); END IF;
  IF (SELECT count(*) FROM henvalt.shopify_connections sc WHERE sc.tenant_id=v_conn.tenant_id AND sc.active IS TRUE)<>1 THEN
    RETURN jsonb_build_object('linked', false);
  END IF;

  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > interval '366 days' THEN
    RAISE EXCEPTION 'invalid_date_range';
  END IF;

  SELECT count(*) INTO v_opportunities
  FROM (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
  WHERE o.tenant_id = v_tenant.id
    AND o.created_at >= p_from AND o.created_at < p_to + interval '1 day';

  SELECT count(*) INTO v_messages
  FROM (SELECT x.* FROM henvalt.recovery_interventions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) ri
  WHERE ri.tenant_id = v_tenant.id
    AND ri.status IN ('SENT', 'DELIVERED')
    AND COALESCE(ri.sent_at, ri.delivered_at, ri.updated_at) >= p_from
    AND COALESCE(ri.sent_at, ri.delivered_at, ri.updated_at) < p_to + interval '1 day';

  SELECT count(DISTINCT oa.order_id) INTO v_recovered
  FROM (SELECT x.* FROM henvalt.order_attributions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_attribution_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.matched_intervention_id)) oa
  WHERE oa.tenant_id = v_tenant.id
    AND oa.evaluated_at >= p_from AND oa.evaluated_at < p_to + interval '1 day'
    AND oa.attribution_confidence = 'CONFIRMED';

  SELECT coalesce(sum(rl.amount), 0) INTO v_revenue
  FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
  WHERE rl.tenant_id = v_tenant.id
    AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
    AND rl.created_at >= p_from AND rl.created_at < p_to + interval '1 day';

  SELECT COALESCE(
    (SELECT NULLIF(btrim(o.currency::text), '')
       FROM (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
      WHERE o.tenant_id = v_tenant.id
      ORDER BY o.updated_at DESC
      LIMIT 1),
    (SELECT NULLIF(btrim(rl.currency::text), '')
       FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
      WHERE rl.tenant_id = v_tenant.id
        AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
      ORDER BY rl.created_at DESC
      LIMIT 1),
    NULLIF(btrim(v_tenant.default_currency::text), ''),
    'USD'
  ) INTO v_currency;

  SELECT coalesce(jsonb_agg(x.item ORDER BY x.created_at DESC), '[]'::jsonb)
  INTO v_activity
  FROM (
    SELECT jsonb_build_object(
      'id', o.id,
      'at', o.created_at,
      'eventType', CASE o.opportunity_type
        WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout'
        WHEN 'ABANDONED_CART' THEN 'abandoned_cart'
        WHEN 'BROWSE_ABANDONMENT' THEN 'browse_abandonment'
        ELSE 'payment_failure'
      END,
      'summary', CASE
        WHEN ri.has_confirmed_attribution IS TRUE THEN 'Recovered'
        WHEN o.status = 'RECOVERED' THEN 'Awaiting confirmed attribution'
        WHEN ri.status IN ('SENT', 'DELIVERED') THEN 'Message sent'
        ELSE lower(replace(o.status::text, '_', ' '))
      END,
      'outcome', CASE
        WHEN ri.has_confirmed_attribution IS TRUE THEN 'recovered'
        WHEN o.status = 'RECOVERED' THEN 'pending'
        WHEN ri.status IN ('SENT', 'DELIVERED') THEN 'sent'
        WHEN ri.status IN ('SKIPPED', 'CANCELLED')
          OR o.status IN ('INELIGIBLE', 'SUPPRESSED') THEN 'skipped'
        ELSE 'pending'
      END,
      'amount', CASE WHEN ri.has_confirmed_attribution IS TRUE THEN ri.attributed_value ELSE NULL END
    ) AS item,
    o.created_at
    FROM (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
    LEFT JOIN LATERAL (
      SELECT ri.status,
        EXISTS (
          SELECT 1
          FROM (SELECT x.* FROM henvalt.order_attributions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_attribution_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.matched_intervention_id)) oa
          WHERE oa.tenant_id = o.tenant_id
            AND oa.opportunity_id = o.id
            AND oa.attribution_confidence = 'CONFIRMED'
        ) AS has_confirmed_attribution,
        (SELECT oa.attributed_value + COALESCE((
             SELECT sum(rl.amount)
               FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
              WHERE rl.tenant_id = oa.tenant_id
                AND rl.order_id = oa.order_id
                AND rl.entry_type = 'ADJUSTMENT'
                AND rl.billable IS TRUE
                AND rl.attribution_confidence = 'CONFIRMED'
           ), 0)
           FROM (SELECT x.* FROM henvalt.order_attributions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_attribution_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.matched_intervention_id)) oa
          WHERE oa.tenant_id = o.tenant_id
            AND oa.opportunity_id = o.id
            AND oa.attribution_confidence = 'CONFIRMED'
          ORDER BY oa.evaluated_at DESC
          LIMIT 1) AS attributed_value
      FROM (SELECT x.* FROM henvalt.recovery_interventions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) ri
      WHERE ri.tenant_id = o.tenant_id AND ri.opportunity_id = o.id
      ORDER BY ri.created_at DESC
      LIMIT 1
    ) ri ON true
    WHERE o.tenant_id = v_tenant.id
      AND o.created_at >= p_from AND o.created_at < p_to + interval '1 day'
    ORDER BY o.created_at DESC
    LIMIT 8
  ) x;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'eventType', e.event_type,
    'opportunities', e.opportunities,
    'interventions', e.interventions,
    'messagesSent', e.messages_sent,
    'recovered', e.recovered,
    'revenueRecovered', e.revenue_recovered
  )), '[]'::jsonb)
  INTO v_by_event
  FROM (
    SELECT m.event_type,
      (SELECT count(*)
         FROM (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
        WHERE o.tenant_id = v_tenant.id
          AND o.opportunity_type::text = any(m.db_types)
          AND o.created_at >= p_from AND o.created_at < p_to + interval '1 day') AS opportunities,
      (SELECT count(*)
         FROM (SELECT x.* FROM henvalt.recovery_interventions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) ri
         JOIN (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
           ON o.id = ri.opportunity_id AND o.tenant_id = ri.tenant_id
        WHERE ri.tenant_id = v_tenant.id
          AND o.opportunity_type::text = any(m.db_types)
          AND ri.created_at >= p_from AND ri.created_at < p_to + interval '1 day') AS interventions,
      (SELECT count(*)
         FROM (SELECT x.* FROM henvalt.recovery_interventions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) ri
         JOIN (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
           ON o.id = ri.opportunity_id AND o.tenant_id = ri.tenant_id
        WHERE ri.tenant_id = v_tenant.id
          AND o.opportunity_type::text = any(m.db_types)
          AND ri.status IN ('SENT', 'DELIVERED')
          AND COALESCE(ri.sent_at, ri.delivered_at, ri.updated_at) >= p_from
          AND COALESCE(ri.sent_at, ri.delivered_at, ri.updated_at) < p_to + interval '1 day') AS messages_sent,
      (SELECT count(DISTINCT oa.order_id)
         FROM (SELECT x.* FROM henvalt.order_attributions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_attribution_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.matched_intervention_id)) oa
         JOIN (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
           ON o.id = oa.opportunity_id AND o.tenant_id = oa.tenant_id
        WHERE oa.tenant_id = v_tenant.id
          AND o.opportunity_type::text = any(m.db_types)
          AND oa.attribution_confidence = 'CONFIRMED'
          AND oa.evaluated_at >= p_from AND oa.evaluated_at < p_to + interval '1 day') AS recovered,
      (SELECT coalesce(sum(rl.amount), 0)
         FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
         JOIN (SELECT x.* FROM henvalt.opportunities x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) o
           ON o.id = rl.opportunity_id AND o.tenant_id = rl.tenant_id
        WHERE rl.tenant_id = v_tenant.id
          AND o.opportunity_type::text = any(m.db_types)
          AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
          AND rl.created_at >= p_from AND rl.created_at < p_to + interval '1 day') AS revenue_recovered
    FROM (VALUES
      ('abandoned_checkout', ARRAY['ABANDONED_CHECKOUT']::text[]),
      ('abandoned_cart', ARRAY['ABANDONED_CART']::text[]),
      ('browse_abandonment', ARRAY['BROWSE_ABANDONMENT']::text[]),
      ('payment_failure', ARRAY['PAYMENT_FAILURE', 'PAYMENT_DECLINED']::text[])
    ) m(event_type, db_types)
  ) e;

  SELECT coalesce(jsonb_agg(item ORDER BY created_at DESC,id),'[]'::jsonb) INTO v_ledger
  FROM (
    SELECT rl.id,rl.created_at,jsonb_build_object(
      'id',rl.id,'order_id',rl.order_id,'amount',rl.amount,'currency',rl.currency,
      'created_at',rl.created_at,'attribution_confidence',rl.attribution_confidence,
      'billable',rl.billable,'billing_status',rl.billing_status,
      'order',jsonb_build_object('shopify_order_id',ord.shopify_order_id,'order_number',ord.order_number,'total_value',ord.total_value),
      'attribution',jsonb_build_object('attribution_method',oa.attribution_method,'attribution_confidence',oa.attribution_confidence),
      'billing',(SELECT coalesce(jsonb_agg(jsonb_build_object('henvalt_percentage',bm.henvalt_percentage,'henvalt_fee',bm.henvalt_fee,'status',bm.status) ORDER BY bm.created_at,bm.id),'[]'::jsonb)
        FROM henvalt.billing_measurements bm WHERE bm.tenant_id=v_tenant.id AND bm.ledger_entry_id=rl.id)
    ) AS item
    FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
    JOIN henvalt.orders ord ON ord.id=rl.order_id AND ord.tenant_id=v_tenant.id AND ord.shopify_connection_id=v_conn.id
    JOIN (SELECT x.* FROM henvalt.order_attributions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id AND x.shopify_connection_id=henvalt.reporting_attribution_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.matched_intervention_id)) oa ON oa.id=rl.attribution_id
    WHERE rl.entry_type='RECOVERY' AND rl.attribution_confidence='CONFIRMED' AND rl.billable IS TRUE
      AND rl.created_at>=p_from AND rl.created_at<p_to+interval '1 day'
    ORDER BY rl.created_at DESC,rl.id LIMIT 50
  ) q;
  RETURN jsonb_build_object(
    'linked', true,
    'connectionId', v_conn.id,
    'ledger', v_ledger,
    'shopName', v_conn.shop_domain,
    'currency', v_currency,
    'metrics', jsonb_build_object(
      'revenueRecovered', v_revenue,
      'currency', v_currency,
      'opportunities', v_opportunities,
      'recoveryRate', CASE WHEN v_opportunities > 0
        THEN round((v_recovered::numeric / v_opportunities::numeric) * 100, 2)
        ELSE NULL END,
      'messagesSent', v_messages,
      'recoveredOrders', v_recovered
    ),
    'activity', v_activity,
    'totals', jsonb_build_object(
      'opportunities', v_opportunities,
      'interventions', (SELECT count(*)
        FROM (SELECT x.* FROM henvalt.recovery_interventions x WHERE x.tenant_id=v_tenant.id AND x.shopify_connection_id=v_conn.id) ri
        WHERE ri.tenant_id = v_tenant.id
          AND ri.created_at >= p_from AND ri.created_at < p_to + interval '1 day'),
      'messagesSent', v_messages,
      'recovered', v_recovered,
      'revenueRecovered', v_revenue
    ),
    'byEvent', v_by_event
  );
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_revenue_series(p_shop_domain text, p_from timestamp with time zone, p_to timestamp with time zone, p_granularity text DEFAULT 'day'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO pg_catalog, henvalt, pg_temp
AS $function$
DECLARE
  v_shop text := lower(trim(p_shop_domain));
  v_tenant_id uuid;
  v_connection_id uuid;
  v_days integer;
  v_previous_from timestamptz;
  v_previous_revenue numeric := 0;
  v_current_revenue numeric := 0;
  v_change_percent numeric;
  v_step interval;
  v_series jsonb;
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from
     OR p_to - p_from > interval '366 days'
     OR p_granularity IS NULL OR p_granularity NOT IN ('day', 'week', 'month') THEN
    RAISE EXCEPTION 'invalid_revenue_series_request';
  END IF;

  SELECT sc.tenant_id, sc.id
    INTO v_tenant_id, v_connection_id
  FROM henvalt.shopify_connections sc
  JOIN henvalt.tenants t ON t.id = sc.tenant_id
  WHERE sc.shop_domain = v_shop
    AND sc.active = true
    AND t.status = 'ACTIVE'
  LIMIT 1;

  IF v_tenant_id IS NULL OR
     (SELECT count(*) FROM henvalt.shopify_connections sc WHERE sc.tenant_id=v_tenant_id AND sc.active IS TRUE)<>1 THEN
    RAISE EXCEPTION 'active_shop_connection_required';
  END IF;

  v_days := (p_to::date - p_from::date) + 1;
  v_previous_from := p_from - make_interval(days => v_days);
  v_step := CASE p_granularity
    WHEN 'week' THEN interval '1 week'
    WHEN 'month' THEN interval '1 month'
    ELSE interval '1 day'
  END;

  SELECT COALESCE(SUM(rl.amount), 0)
    INTO v_current_revenue
  FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant_id AND x.shopify_connection_id=v_connection_id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
  WHERE rl.tenant_id = v_tenant_id
    AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
    AND rl.created_at >= p_from
    AND rl.created_at < p_to + interval '1 day';

  SELECT COALESCE(SUM(rl.amount), 0)
    INTO v_previous_revenue
  FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant_id AND x.shopify_connection_id=v_connection_id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
  WHERE rl.tenant_id = v_tenant_id
    AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
    AND rl.created_at >= v_previous_from
    AND rl.created_at < p_from;

  v_change_percent := CASE
    WHEN v_previous_revenue <> 0
      THEN round(((v_current_revenue - v_previous_revenue) / abs(v_previous_revenue)) * 100, 2)
    ELSE NULL
  END;

  WITH buckets AS (
    SELECT generate_series(
      date_trunc(p_granularity, p_from),
      date_trunc(p_granularity, p_to),
      v_step
    ) AS bucket
  ),
  totals AS (
    SELECT date_trunc(p_granularity, rl.created_at) AS bucket,
           SUM(rl.amount) AS revenue
    FROM (SELECT x.* FROM henvalt.revenue_ledger x WHERE x.tenant_id=v_tenant_id AND x.shopify_connection_id=v_connection_id AND x.shopify_connection_id=henvalt.reporting_ledger_connection(x.tenant_id,x.order_id,x.opportunity_id,x.recovery_id,x.attribution_id)) rl
    WHERE rl.tenant_id = v_tenant_id
      AND rl.entry_type IN ('RECOVERY', 'ADJUSTMENT') AND rl.billable IS TRUE AND rl.attribution_confidence = 'CONFIRMED'
      AND rl.created_at >= p_from
      AND rl.created_at < p_to + interval '1 day'
    GROUP BY 1
  )
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'bucket', b.bucket,
        'recovered_revenue', COALESCE(t.revenue, 0)
      )
      ORDER BY b.bucket
    ),
    '[]'::jsonb
  )
  INTO v_series
  FROM buckets b
  LEFT JOIN totals t USING (bucket);

  RETURN jsonb_build_object(
    'connectionId', v_connection_id,
    'series', v_series,
    'current_revenue', v_current_revenue,
    'previous_revenue', v_previous_revenue,
    'change_percent', v_change_percent,
    'previous_from', v_previous_from,
    'previous_to', p_from - interval '1 day'
  );
END;
$function$;

-- Dashboard Edge Function verifies the Supabase user and resolves exactly one tenant
-- membership before invoking these SECURITY DEFINER reporting RPCs with service_role.
-- Direct client execution would bypass that membership check because the RPCs accept
-- a shop domain and are SECURITY DEFINER.
REVOKE ALL ON FUNCTION henvalt.control_plane_dashboard_summary(text, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION henvalt.control_plane_revenue_series(text, timestamptz, timestamptz, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.control_plane_dashboard_summary(text, timestamptz, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION henvalt.control_plane_revenue_series(text, timestamptz, timestamptz, text) TO service_role;

COMMIT;
