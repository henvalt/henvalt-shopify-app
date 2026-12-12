-- CANDIDATE ONLY. Connection-scoped Shopify customer export.
-- Depends on 20261212000100_privacy_receipt_connection_pin.sql.
-- Replaces the interim fail-closed wrapper from 20261212000200 only after
-- disposable two-store isolation tests pass. Do not deploy independently.

begin;

-- This exporter assumes exact-store lineage columns on every source table.
-- The current production schema does not contain these columns. Refuse to
-- install a function that would only fail later when a privacy request runs.
do $preflight$
declare
  v_table text;
begin
  if to_regclass('henvalt.delivery_generation_incidents') is null
     or to_regclass('henvalt.delivery_retry_commands') is null
     or to_regclass('henvalt.delivery_retry_jobs') is null then
    raise exception 'connection-scoped customer export blocked: delivery incident/retry dependency tables are missing from this database';
  end if;

  foreach v_table in array array[
    'customers','checkouts','orders','sessions','opportunities',
    'recovery_sequences','recovery_interventions','delivery_requests',
    'delivery_attempts','canonical_events','webhook_events'
  ] loop
    if not exists (
      select 1 from information_schema.columns
      where table_schema='henvalt'
        and table_name=v_table
        and column_name='shopify_connection_id'
    ) then
      raise exception 'connection-scoped customer export blocked: henvalt.% lacks shopify_connection_id; implement and backfill verified store lineage first', v_table;
    end if;
  end loop;
end;
$preflight$;

create or replace function henvalt.export_shopify_customer_data_scoped(
  p_tenant_id uuid,
  p_shopify_connection_id uuid,
  p_shopify_customer_id text,
  p_customer_email text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_email text := nullif(lower(trim(p_customer_email)), '');
  v_customer_ids uuid[];
  v_checkout_ids uuid[];
  v_order_ids uuid[];
  v_session_ids uuid[];
  v_opportunity_ids uuid[];
  v_intervention_ids uuid[];
  v_recovery_ids uuid[];
  v_delivery_request_ids uuid[];
  v_conversation_ids uuid[];
  v_provider_event_ids uuid[];
  v_found boolean := false;
  v_ambiguous boolean := false;
  v_result jsonb;
begin
  if p_tenant_id is null
     or p_shopify_connection_id is null
     or nullif(trim(p_shopify_customer_id), '') is null then
    raise exception 'tenant, verified connection, and Shopify customer id are required';
  end if;

  perform 1
  from henvalt.shopify_connections c
  where c.id = p_shopify_connection_id
    and c.tenant_id = p_tenant_id
  for key share;

  if not found then
    raise exception 'privacy export connection does not belong to tenant';
  end if;

  -- Resolve identity only inside the pinned store connection. Email is a
  -- secondary key within this store, never a tenant-wide lookup.
  select coalesce(array_agg(c.id), array[]::uuid[])
    into v_customer_ids
  from henvalt.customers c
  where c.tenant_id = p_tenant_id
    and c.shopify_connection_id = p_shopify_connection_id
    and c.shopify_customer_id = p_shopify_customer_id;

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_checkout_ids
  from henvalt.checkouts x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and x.customer_id = any(v_customer_ids);

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_order_ids
  from henvalt.orders x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and (
      x.customer_id = any(v_customer_ids)
      or x.checkout_id = any(v_checkout_ids)
    );

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_session_ids
  from henvalt.sessions x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and (
      x.customer_id = any(v_customer_ids)
      or x.session_reference in (
        select c.session_reference from henvalt.checkouts c
        where c.id = any(v_checkout_ids) and c.session_reference is not null
      )
    );

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_opportunity_ids
  from henvalt.opportunities x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and (
      x.customer_id = any(v_customer_ids)
      or x.checkout_id = any(v_checkout_ids)
    );

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_recovery_ids
  from henvalt.recovery_sequences x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and x.opportunity_id = any(v_opportunity_ids);

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_intervention_ids
  from henvalt.recovery_interventions x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and x.opportunity_id = any(v_opportunity_ids)
    and x.sequence_id = any(v_recovery_ids);

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_delivery_request_ids
  from henvalt.delivery_requests x
  where x.tenant_id = p_tenant_id
    and x.shopify_connection_id = p_shopify_connection_id
    and x.intervention_id = any(v_intervention_ids)
    and (x.opportunity_id is null or x.opportunity_id = any(v_opportunity_ids));

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_conversation_ids
  from henvalt.customer_conversations x
  where x.tenant_id = p_tenant_id
    and (
      x.customer_id = any(v_customer_ids)
      or x.opportunity_id = any(v_opportunity_ids)
      or x.intervention_id = any(v_intervention_ids)
      or x.delivery_request_id = any(v_delivery_request_ids)
      or x.recovery_id = any(v_recovery_ids)
    );

  select coalesce(array_agg(x.id), array[]::uuid[])
    into v_provider_event_ids
  from henvalt.provider_events x
  where x.tenant_id = p_tenant_id
    and x.delivery_request_id = any(v_delivery_request_ids);

  -- Tenant-only operational records cannot be attributed to a store from
  -- email/JSON matching. If a possible match exists, withhold the whole export
  -- for manual review rather than silently omitting or leaking it.
  select
    exists (
      select 1 from henvalt.processing_errors x
      where x.tenant_id = p_tenant_id
        and (
          x.entity_id = any(
            v_customer_ids || v_checkout_ids || v_order_ids || v_session_ids ||
            v_opportunity_ids || v_intervention_ids || v_recovery_ids || v_delivery_request_ids
          )
          or x.payload #>> '{customer,id}' = p_shopify_customer_id
          or x.payload #>> '{id}' = p_shopify_customer_id
          or (v_email is not null and lower(coalesce(
            x.payload #>> '{customer,email}', x.payload #>> '{email}', ''
          )) = v_email)
        )
    )
    or exists (
      select 1 from henvalt.background_jobs x
      where x.tenant_id = p_tenant_id
        and (
          x.payload #>> '{customer,id}' = p_shopify_customer_id
          or x.payload #>> '{id}' = p_shopify_customer_id
          or x.payload->>'entity_id' in (
            select ids.id::text
            from unnest(
              v_customer_ids || v_checkout_ids || v_order_ids || v_session_ids ||
              v_opportunity_ids || v_intervention_ids || v_recovery_ids || v_delivery_request_ids
            ) as ids(id)
          )
          or x.payload->>'checkout_id' in (select id::text from unnest(v_checkout_ids) as q(id))
          or x.payload->>'order_id' in (select id::text from unnest(v_order_ids) as q(id))
          or x.payload->>'session_id' in (select id::text from unnest(v_session_ids) as q(id))
          or x.payload->>'opportunity_id' in (select id::text from unnest(v_opportunity_ids) as q(id))
          or x.payload->>'intervention_id' in (select id::text from unnest(v_intervention_ids) as q(id))
          or x.payload->>'recovery_id' in (select id::text from unnest(v_recovery_ids) as q(id))
          or x.payload->>'delivery_request_id' in (select id::text from unnest(v_delivery_request_ids) as q(id))
          or (v_email is not null and lower(coalesce(
            x.payload #>> '{customer,email}', x.payload #>> '{email}', ''
          )) = v_email)
        )
    )
    or exists (
      select 1 from henvalt.audit_log x
      where x.tenant_id = p_tenant_id
        and (
          x.entity_id = any(
            v_customer_ids || v_checkout_ids || v_order_ids || v_session_ids ||
            v_opportunity_ids || v_intervention_ids || v_recovery_ids || v_delivery_request_ids
          )
          or x.payload #>> '{customer,id}' = p_shopify_customer_id
          or x.payload #>> '{id}' = p_shopify_customer_id
          or (v_email is not null and lower(coalesce(
            x.payload #>> '{customer,email}', x.payload #>> '{email}', ''
          )) = v_email)
        )
    )
    or exists (
      select 1 from henvalt.email_suppressions x
      where x.tenant_id = p_tenant_id
        and (x.customer_id is null or not (x.customer_id = any(v_customer_ids)))
        and v_email is not null
        and lower(x.email_normalized) = v_email
    )
    or exists (
      select 1 from henvalt.customers c
      where c.tenant_id=p_tenant_id
        and c.shopify_connection_id=p_shopify_connection_id
        and v_email is not null
        and lower(c.email)=v_email
        and c.shopify_customer_id is distinct from p_shopify_customer_id
    )
    or exists (
      select 1 from henvalt.checkouts x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and v_email is not null
        and lower(x.email)=v_email
        and (x.customer_id is null or not (x.customer_id = any(v_customer_ids)))
    )
    or exists (
      select 1 from henvalt.canonical_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and v_email is not null
        and lower(x.email)=v_email
        and x.customer_reference is distinct from p_shopify_customer_id
    )
    or exists (
      select 1 from henvalt.webhook_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and v_email is not null
        and lower(coalesce(x.payload #>> '{customer,email}',x.payload #>> '{email}',''))=v_email
        and coalesce(x.payload #>> '{customer,id}',x.payload #>> '{id}','') <> p_shopify_customer_id
    )
    into v_ambiguous;

  -- Reject cross-connection relationships even when the row itself carries
  -- the requested connection UUID. Tenant-qualified FKs alone do not prove
  -- that a referenced checkout/session belongs to the same Shopify store.
  -- Legacy or cross-store rows with a direct FK to this store's roots
  -- must not disappear merely because their own connection pin is NULL or
  -- points elsewhere. Such records require manual review.
  v_ambiguous := v_ambiguous
    or exists (
      select 1 from henvalt.customers c
      where c.tenant_id=p_tenant_id
        and c.shopify_connection_id is null
        and c.shopify_customer_id=p_shopify_customer_id
    )
    or exists (
      select 1 from henvalt.checkouts c
      where c.tenant_id=p_tenant_id
        and c.shopify_connection_id is distinct from p_shopify_connection_id
        and c.customer_id = any(v_customer_ids)
    )
    or exists (
      select 1 from henvalt.orders o
      where o.tenant_id=p_tenant_id
        and o.shopify_connection_id is distinct from p_shopify_connection_id
        and (o.customer_id = any(v_customer_ids) or o.checkout_id = any(v_checkout_ids))
    )
    or exists (
      select 1 from henvalt.sessions s
      where s.tenant_id=p_tenant_id
        and s.shopify_connection_id is distinct from p_shopify_connection_id
        and (
          s.customer_id = any(v_customer_ids)
          or s.session_reference in (
            select c.session_reference from henvalt.checkouts c
            where c.id = any(v_checkout_ids) and c.session_reference is not null
          )
        )
    )
    or exists (
      select 1 from henvalt.opportunities o
      where o.tenant_id=p_tenant_id
        and o.shopify_connection_id is distinct from p_shopify_connection_id
        and (o.customer_id = any(v_customer_ids) or o.checkout_id = any(v_checkout_ids))
    )
    or exists (
      select 1 from henvalt.recovery_sequences rs
      where rs.tenant_id=p_tenant_id
        and rs.shopify_connection_id is distinct from p_shopify_connection_id
        and rs.opportunity_id = any(v_opportunity_ids)
    )
    or exists (
      select 1 from henvalt.recovery_interventions ri
      where ri.tenant_id=p_tenant_id
        and ri.shopify_connection_id is distinct from p_shopify_connection_id
        and (ri.opportunity_id = any(v_opportunity_ids) or ri.sequence_id = any(v_recovery_ids))
    )
    or exists (
      select 1 from henvalt.delivery_requests dr
      where dr.tenant_id=p_tenant_id
        and dr.shopify_connection_id is distinct from p_shopify_connection_id
        and (
          dr.intervention_id = any(v_intervention_ids)
          or dr.opportunity_id = any(v_opportunity_ids)
          or dr.recovery_id = any(v_recovery_ids)
        )
    )
    or exists (
      select 1 from henvalt.delivery_attempts da
      where da.tenant_id=p_tenant_id
        and da.shopify_connection_id is distinct from p_shopify_connection_id
        and da.delivery_request_id = any(v_delivery_request_ids)
    )
    or exists (
      select 1 from henvalt.canonical_events ce
      where ce.tenant_id=p_tenant_id
        and ce.shopify_connection_id is null
        and ce.customer_reference=p_shopify_customer_id
    )
    or exists (
      select 1 from henvalt.webhook_events we
      where we.tenant_id=p_tenant_id
        and we.shopify_connection_id is null
        and (
          we.payload #>> '{customer,id}'=p_shopify_customer_id
          or we.payload #>> '{id}'=p_shopify_customer_id
        )
    )
    or exists (
      select 1 from henvalt.orders o
      where o.tenant_id=p_tenant_id
        and o.shopify_connection_id=p_shopify_connection_id
        and (o.customer_id = any(v_customer_ids) or o.checkout_id = any(v_checkout_ids))
        and (
          (o.customer_id is not null and not (o.customer_id = any(v_customer_ids)))
          or (o.checkout_id is not null and not (o.checkout_id = any(v_checkout_ids)))
          or (
            o.session_reference is not null
            and exists (
              select 1 from henvalt.sessions s
              where s.tenant_id=p_tenant_id
                and s.session_reference=o.session_reference
                and s.shopify_connection_id is distinct from p_shopify_connection_id
            )
          )
        )
    )
    or exists (
      select 1 from henvalt.opportunities o
      where o.tenant_id=p_tenant_id
        and o.shopify_connection_id=p_shopify_connection_id
        and (o.customer_id = any(v_customer_ids) or o.checkout_id = any(v_checkout_ids))
        and (
          (o.customer_id is not null and not (o.customer_id = any(v_customer_ids)))
          or (o.checkout_id is not null and not (o.checkout_id = any(v_checkout_ids)))
          or (
            o.source_event_id is not null
            and not exists (
              select 1 from henvalt.canonical_events ce
              where ce.id=o.source_event_id
                and ce.tenant_id=p_tenant_id
                and ce.shopify_connection_id=p_shopify_connection_id
                and ce.customer_reference=p_shopify_customer_id
            )
          )
        )
    )
    or exists (
      select 1 from henvalt.sessions s
      where s.tenant_id=p_tenant_id
        and s.shopify_connection_id=p_shopify_connection_id
        and (
          s.customer_id = any(v_customer_ids)
          or s.session_reference in (
            select c.session_reference from henvalt.checkouts c
            where c.id = any(v_checkout_ids) and c.session_reference is not null
          )
        )
        and (
          (s.customer_id is not null and not (s.customer_id = any(v_customer_ids)))
          or exists (
            select 1 from henvalt.checkouts other_store_checkout
            where other_store_checkout.tenant_id=p_tenant_id
              and other_store_checkout.session_reference=s.session_reference
              and other_store_checkout.shopify_connection_id is distinct from p_shopify_connection_id
          )
        )
    )
    or exists (
      select 1 from henvalt.recovery_interventions ri
      where ri.tenant_id=p_tenant_id
        and ri.shopify_connection_id=p_shopify_connection_id
        and (
          ri.opportunity_id = any(v_opportunity_ids)
          or (v_email is not null and lower(ri.recipient_reference)=v_email)
        )
        and (
          not (ri.opportunity_id = any(v_opportunity_ids))
          or not (ri.sequence_id = any(v_recovery_ids))
        )
    )
    or exists (
      select 1 from henvalt.delivery_requests dr
      where dr.tenant_id=p_tenant_id
        and dr.shopify_connection_id=p_shopify_connection_id
        and (
          dr.intervention_id = any(v_intervention_ids)
          or dr.opportunity_id = any(v_opportunity_ids)
          or (v_email is not null and lower(dr.recipient_reference)=v_email)
        )
        and (
          not (dr.intervention_id = any(v_intervention_ids))
          or (dr.opportunity_id is not null and not (dr.opportunity_id = any(v_opportunity_ids)))
          or (dr.recovery_id is not null and not (dr.recovery_id = any(v_recovery_ids)))
        )
    )
    or exists (
      select 1 from henvalt.customer_conversations cc
      where cc.tenant_id=p_tenant_id
        and (
          cc.customer_id = any(v_customer_ids)
          or cc.opportunity_id = any(v_opportunity_ids)
          or cc.intervention_id = any(v_intervention_ids)
          or cc.delivery_request_id = any(v_delivery_request_ids)
          or cc.recovery_id = any(v_recovery_ids)
        )
        and (
          not (cc.customer_id = any(v_customer_ids))
          or not (cc.opportunity_id = any(v_opportunity_ids))
          or not (cc.intervention_id = any(v_intervention_ids))
          or not (cc.delivery_request_id = any(v_delivery_request_ids))
          or not (cc.recovery_id = any(v_recovery_ids))
        )
    )
    or exists (
      select 1 from henvalt.delivery_generation_incidents dgi
      where dgi.tenant_id=p_tenant_id
        and (
          dgi.delivery_request_id = any(v_delivery_request_ids)
          or dgi.intervention_id = any(v_intervention_ids)
          or dgi.provider_event_id = any(v_provider_event_ids)
        )
    )
    or exists (
      select 1 from henvalt.delivery_retry_commands drc
      where drc.tenant_id=p_tenant_id
        and (
          drc.delivery_request_id = any(v_delivery_request_ids)
          or drc.intervention_id = any(v_intervention_ids)
        )
    )
    or exists (
      select 1 from henvalt.delivery_retry_jobs drj
      where drj.tenant_id=p_tenant_id
        and (
          drj.delivery_request_id = any(v_delivery_request_ids)
          or drj.intervention_id = any(v_intervention_ids)
        )
    )
    or exists (
      select 1 from henvalt.conversation_messages cm
      where cm.tenant_id=p_tenant_id
        and cm.conversation_id in (
          select cc.id from henvalt.customer_conversations cc
          where cc.tenant_id=p_tenant_id
            and (
              cc.customer_id = any(v_customer_ids)
              or cc.opportunity_id = any(v_opportunity_ids)
              or cc.intervention_id = any(v_intervention_ids)
              or cc.delivery_request_id = any(v_delivery_request_ids)
              or cc.recovery_id = any(v_recovery_ids)
            )
        )
        and not (cm.provider_event_id = any(v_provider_event_ids))
    );

  if v_ambiguous then
    return jsonb_build_object(
      'found', false,
      'review_required', true,
      'reason', 'customer_export_contains_unscoped_tenant_records'
    );
  end if;

  select
    cardinality(v_customer_ids) > 0
    or cardinality(v_checkout_ids) > 0
    or cardinality(v_order_ids) > 0
    or cardinality(v_session_ids) > 0
    or cardinality(v_opportunity_ids) > 0
    or cardinality(v_intervention_ids) > 0
    or cardinality(v_delivery_request_ids) > 0
    or exists (
      select 1 from henvalt.canonical_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and (
          x.customer_reference=p_shopify_customer_id
        )
    )
    or exists (
      select 1 from henvalt.webhook_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and (
          x.payload #>> '{customer,id}'=p_shopify_customer_id
          or x.payload #>> '{id}'=p_shopify_customer_id
        )
    )
  into v_found;

  if not v_found then
    return jsonb_build_object('found', false, 'review_required', false);
  end if;

  select jsonb_build_object(
    'found', true,
    'review_required', false,
    'customer', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'metadata')
      from henvalt.customers x
      where x.id = any(v_customer_ids)
    ), '[]'::jsonb),
    'checkouts', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'checkout_token' - 'metadata')
      from henvalt.checkouts x
      where x.id = any(v_checkout_ids)
    ), '[]'::jsonb),
    'orders', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'metadata' - 'tracking_token')
      from henvalt.orders x
      where x.id = any(v_order_ids)
    ), '[]'::jsonb),
    'sessions', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'metadata')
      from henvalt.sessions x
      where x.id = any(v_session_ids)
    ), '[]'::jsonb),
    'session_aliases', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id')
      from henvalt.session_aliases x
      where x.tenant_id=p_tenant_id
        and x.session_reference in (
          select s.session_reference from henvalt.sessions s
          where s.id = any(v_session_ids)
        )
    ), '[]'::jsonb),
    'recovery_sequences', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id')
      from henvalt.recovery_sequences x
      where x.id = any(v_recovery_ids)
    ), '[]'::jsonb),
    'opportunities', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'metadata' - 'idempotency_key' - 'correlation_id')
      from henvalt.opportunities x
      where x.id = any(v_opportunity_ids)
    ), '[]'::jsonb),
    'conversations', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'reply_token_hash')
      from henvalt.customer_conversations x
      where x.id = any(v_conversation_ids)
    ), '[]'::jsonb),
    'conversation_messages', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'headers' - 'attachments' - 'ai_draft')
      from henvalt.conversation_messages x
      where x.tenant_id=p_tenant_id
        and x.conversation_id = any(v_conversation_ids)
        and (x.provider_event_id is null or x.provider_event_id = any(v_provider_event_ids))
    ), '[]'::jsonb),
    'delivery_requests', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'tracking_token' - 'message_reference' - 'idempotency_key' - 'correlation_id')
      from henvalt.delivery_requests x
      where x.id = any(v_delivery_request_ids)
    ), '[]'::jsonb),
    'delivery_attempts', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'provider_response')
      from henvalt.delivery_attempts x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and x.delivery_request_id = any(v_delivery_request_ids)
    ), '[]'::jsonb),
    'messages', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'tracking_token_id' - 'metadata')
      from henvalt.messages x
      where x.tenant_id=p_tenant_id and x.intervention_id = any(v_intervention_ids)
    ), '[]'::jsonb),
    'provider_events', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'payload' - 'processing_result')
      from henvalt.provider_events x
      where x.id = any(v_provider_event_ids)
    ), '[]'::jsonb),
    'recovery_interventions', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'idempotency_key' - 'correlation_id')
      from henvalt.recovery_interventions x
      where x.id = any(v_intervention_ids)
    ), '[]'::jsonb),
    'tracking_tokens', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'token' - 'destination_url')
      from henvalt.tracking_tokens x
      where x.tenant_id=p_tenant_id and x.intervention_id = any(v_intervention_ids)
    ), '[]'::jsonb),
    'unsubscribe_tokens', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'token_hash' - 'metadata')
      from henvalt.unsubscribe_tokens x
      where x.tenant_id=p_tenant_id and x.customer_id = any(v_customer_ids)
    ), '[]'::jsonb),
    'webhook_events', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'payload' - 'metadata')
      from henvalt.webhook_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and (
          x.payload #>> '{customer,id}'=p_shopify_customer_id
          or x.payload #>> '{id}'=p_shopify_customer_id
        )
    ), '[]'::jsonb),
    'email_suppressions', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'provider_event_hash')
      from henvalt.email_suppressions x
      where x.tenant_id=p_tenant_id and x.customer_id = any(v_customer_ids)
    ), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(to_jsonb(x) - 'tenant_id' - 'shopify_connection_id' - 'payload' - 'metadata' - 'idempotency_key' - 'correlation_id')
      from henvalt.canonical_events x
      where x.tenant_id=p_tenant_id
        and x.shopify_connection_id=p_shopify_connection_id
        and x.customer_reference=p_shopify_customer_id
    ), '[]'::jsonb),
    'generated_at', now()
  ) into v_result;

  return v_result;
end;
$function$;

revoke all on function henvalt.export_shopify_customer_data_scoped(uuid, uuid, text, text)
  from public, anon, authenticated, service_role;

create or replace function henvalt.export_shopify_customer_data_with_lease(
  p_privacy_request_id uuid,
  p_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_request henvalt.shopify_privacy_requests%rowtype;
  v_customer_email text;
  v_result jsonb;
  v_updated integer;
  v_connection_domain text;
  v_connection_shop_id text;
begin
  if p_privacy_request_id is null or p_lease_token is null then
    raise exception 'request id and lease token are required';
  end if;

  select * into v_request
  from henvalt.shopify_privacy_requests
  where id=p_privacy_request_id
  for update;

  if not found
    or v_request.topic <> 'customers/data_request'
    or v_request.status <> 'PROCESSING'
    or v_request.lease_token is distinct from p_lease_token
    or v_request.lease_expires_at is null
    or v_request.lease_expires_at <= now()
    or v_request.tenant_id is null
    or v_request.shopify_connection_id is null
  then
    raise exception 'privacy request lease or pinned connection is not current';
  end if;

  select lower(c.shop_domain), c.shopify_shop_id
    into v_connection_domain, v_connection_shop_id
  from henvalt.shopify_connections c
  where c.id=v_request.shopify_connection_id
    and c.tenant_id=v_request.tenant_id
  for key share;

  if not found
    or v_connection_domain is distinct from lower(v_request.shop_domain)
    or v_connection_shop_id is distinct from v_request.shopify_shop_id
  then
    raise exception 'privacy request pinned connection identity no longer matches';
  end if;

  v_customer_email := nullif(lower(trim(coalesce(
    v_request.payload #>> '{customer,email}',
    v_request.payload #>> '{email}'
  ))), '');

  if nullif(trim(v_request.customer_id), '') is null then
    update henvalt.shopify_privacy_requests
    set result_payload=null,
        result_expires_at=null
    where id=p_privacy_request_id
      and status='PROCESSING'
      and lease_token=p_lease_token
      and lease_expires_at > now();
    get diagnostics v_updated = row_count;
    if v_updated <> 1 then raise exception 'privacy request lease expired during identity review'; end if;
    return jsonb_build_object(
      'found', false,
      'review_required', true,
      'reason', 'shopify_customer_id_missing_connection_scoped_export_requires_review'
    );
  end if;

  v_result := henvalt.export_shopify_customer_data_scoped(
    v_request.tenant_id,
    v_request.shopify_connection_id,
    v_request.customer_id,
    v_customer_email
  );

  if coalesce((v_result->>'review_required')::boolean, false) then
    update henvalt.shopify_privacy_requests
    set result_payload=null,
        result_expires_at=null
    where id=p_privacy_request_id
      and status='PROCESSING'
      and lease_token=p_lease_token
      and lease_expires_at > now();

    get diagnostics v_updated = row_count;
    if v_updated <> 1 then raise exception 'privacy request lease expired during review disposition'; end if;
    return v_result;
  end if;

  if coalesce((v_result->>'found')::boolean, false) then
    update henvalt.shopify_privacy_requests
    set result_payload=v_result,
        result_expires_at=now() + interval '30 days'
    where id=p_privacy_request_id
      and status='PROCESSING'
      and lease_token=p_lease_token
      and lease_expires_at > now();

    get diagnostics v_updated = row_count;
    if v_updated <> 1 then raise exception 'privacy request lease expired while storing scoped export'; end if;
  else
    update henvalt.shopify_privacy_requests
    set result_payload=null,
        result_expires_at=null
    where id=p_privacy_request_id
      and status='PROCESSING'
      and lease_token=p_lease_token
      and lease_expires_at > now();

    get diagnostics v_updated = row_count;
    if v_updated <> 1 then raise exception 'privacy request lease expired while clearing empty export'; end if;
  end if;

  return v_result;
end;
$function$;

commit;
