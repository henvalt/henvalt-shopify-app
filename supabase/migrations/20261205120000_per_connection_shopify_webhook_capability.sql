-- Per-connection Shopify webhook capability. Candidate only; do not apply
-- until the complete migration chain is validated against a faithful schema.
--
-- Shopify's body HMAC authenticates the body, not X-Shopify-Shop-Domain.
-- Each webhook destination carries a distinct unguessable capability per
-- Shopify connection and exact topic. Only its SHA-256 digest is persisted.

-- A capability is scoped to one connection AND one exact Shopify topic.
-- The unique digest prevents accidental cross-connection/topic reuse.
create table if not exists henvalt.shopify_webhook_ingress_capabilities (
  shopify_connection_id uuid not null references henvalt.shopify_connections(id) on delete cascade,
  tenant_id uuid not null references henvalt.tenants(id) on delete cascade,
  topic text not null check (topic in (
    'orders/create','orders/updated','orders/paid','orders/cancelled',
    'refunds/create','order_transactions/create','checkouts/create',
    'checkouts/update','carts/create','carts/update',
    'customers_email_marketing_consent/update','app/uninstalled'
  )),
  token_hash text not null check (token_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default now(),
  rotated_at timestamptz not null default now(),
  primary key (shopify_connection_id, topic, token_hash),
  unique (token_hash)
);

revoke all on table henvalt.shopify_webhook_ingress_capabilities from public, anon, authenticated, service_role;

-- Keep table UPDATE privileges unchanged; OAuth rotates the digest through
-- this narrow service-role-only function instead of a direct PostgREST PATCH.
drop function if exists henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text);

create function henvalt.set_shopify_webhook_ingress_capability_v1(
  p_connection_id uuid,
  p_tenant_id uuid,
  p_topic text,
  p_token_hash text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_rows integer;
begin
  if p_connection_id is null
     or p_tenant_id is null
     or p_topic is null
     or p_topic not in (
       'orders/create','orders/updated','orders/paid','orders/cancelled',
       'refunds/create','order_transactions/create','checkouts/create',
       'checkouts/update','carts/create','carts/update',
       'customers_email_marketing_consent/update','app/uninstalled'
     )
     or p_token_hash is null
     or p_token_hash !~ '^[0-9a-f]{64}$' then
    return false;
  end if;

  insert into henvalt.shopify_webhook_ingress_capabilities(
    shopify_connection_id, tenant_id, topic, token_hash, rotated_at
  )
  select sc.id, sc.tenant_id, p_topic, p_token_hash, now()
    from henvalt.shopify_connections sc
   where sc.id = p_connection_id
     and sc.tenant_id = p_tenant_id
     and sc.active = true
  on conflict (shopify_connection_id, topic, token_hash) do nothing;

  get diagnostics v_rows = row_count;
  if v_rows = 1 then return true; end if;

  return exists (
    select 1 from henvalt.shopify_webhook_ingress_capabilities cap
     where cap.shopify_connection_id = p_connection_id
       and cap.tenant_id = p_tenant_id
       and cap.topic = p_topic
       and cap.token_hash = p_token_hash
  );
end;
$function$;

revoke all on function henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)
  from public, anon, authenticated;
grant execute on function henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)
  to service_role;
 
-- Retire previous capability epochs only after Shopify subscriptions have
-- all been moved to and verified at the new destinations. Until this RPC is
-- called, old and new capabilities remain valid, avoiding a delivery gap.
create or replace function henvalt.retire_shopify_webhook_ingress_capabilities_v1(
  p_connection_id uuid,
  p_tenant_id uuid,
  p_topic text,
  p_current_token_hash text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $function$
begin
  if p_connection_id is null or p_tenant_id is null or p_topic is null
     or p_current_token_hash is null
     or p_current_token_hash !~ '^[0-9a-f]{64}
-- Exact-body replay fingerprints are scoped to a capability epoch.
-- The raw body is authenticated by Shopify HMAC before this RPC; only its
-- SHA-256 digest is retained. A new OAuth epoch is accepted alongside the old
-- one until every Shopify destination is verified, then the old epoch retires.
create table if not exists henvalt.shopify_webhook_payload_fingerprints (
  shopify_connection_id uuid not null references henvalt.shopify_connections(id) on delete cascade,
  topic text not null check (topic in (
    'orders/create','orders/updated','orders/paid','orders/cancelled',
    'refunds/create','order_transactions/create','checkouts/create',
    'checkouts/update','carts/create','carts/update',
    'customers_email_marketing_consent/update','app/uninstalled'
  )),
  token_hash text not null check (token_hash ~ '^[0-9a-f]{64}
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_bytes bytea;
  v_raw_payload jsonb;
  v_payload_sha256 text;
  v_effective_source_event_id text;
  v_effective_idempotency_key text;
  v_existing_source_event_id text;
  v_existing_idempotency_key text;
  v_existing_event_id uuid;
  v_existing_topic text;
  v_existing_payload jsonb;
  v_existing_connection_id uuid;
  v_fingerprint_event_id uuid;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or p_topic not in (
       'orders/create','orders/updated','orders/paid','orders/cancelled',
       'refunds/create','order_transactions/create','checkouts/create',
       'checkouts/update','carts/create','carts/update',
       'customers_email_marketing_consent/update','app/uninstalled'
     )
     or nullif(btrim(p_delivery_id), '') is null
     or length(p_delivery_id) > 200
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_bytes := decode(p_raw_body_base64, 'base64');
    v_raw_payload := convert_from(v_raw_bytes, 'UTF8')::jsonb;
    v_payload_sha256 := encode(extensions.digest(v_raw_bytes, 'sha256'), 'hex');
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload
     or v_payload_sha256 !~ '^[0-9a-f]{64}$' then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold connection/tenant identity stable through durable ingestion.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
    join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Serialize identical bodies for this exact connection/topic/capability
  -- epoch. This closes the changed-delivery-ID replay gap without trusting
  -- any unsigned Shopify delivery/event ID header.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_connection_id::text || ':' || p_topic || ':' ||
      p_ingress_token_hash || ':' || v_payload_sha256,
      0
    )
  );

  select fp.webhook_event_id, w.source_event_id, w.idempotency_key
    into v_fingerprint_event_id, v_existing_source_event_id, v_existing_idempotency_key
    from henvalt.shopify_webhook_payload_fingerprints fp
    join henvalt.webhook_events w on w.id = fp.webhook_event_id
   where fp.shopify_connection_id = v_connection_id
     and fp.topic = p_topic
     and fp.token_hash = p_ingress_token_hash
     and fp.payload_sha256 = v_payload_sha256
   for update of fp, w;

  if found then
    v_effective_source_event_id := v_existing_source_event_id;
    v_effective_idempotency_key := v_existing_idempotency_key;
  else
    v_effective_source_event_id :=
      'shopify-connection:' || v_connection_id::text || ':' || p_topic || ':delivery:' || p_delivery_id;
    v_effective_idempotency_key :=
      'shopify-connection:' || v_connection_id::text || ':' || p_topic || ':' || p_delivery_id;

    -- Reusing one delivery ID for different content is an identity conflict,
    -- not a retry. Never merge it into an earlier webhook row.
    select w.id, w.topic, w.payload, w.shopify_connection_id
      into v_existing_event_id, v_existing_topic, v_existing_payload, v_existing_connection_id
      from henvalt.webhook_events w
     where w.tenant_id = v_tenant_id
       and w.source = 'shopify'
       and (
         w.source_event_id = v_effective_source_event_id
         or w.idempotency_key = v_effective_idempotency_key
       )
     order by w.received_at desc
     limit 1
     for update;

    if found and (
      v_existing_topic is distinct from p_topic
      or v_existing_payload is distinct from p_payload
      or v_existing_connection_id is distinct from v_connection_id
    ) then
      return query select 409, 'delivery_identity_conflict', v_tenant_id,
        null::uuid, null::uuid, null::henvalt.job_status, true, false,
        null::text, null::uuid;
      return;
    end if;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      v_effective_source_event_id,
      p_topic,
      v_effective_idempotency_key,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'shopify_payload_sha256', v_payload_sha256,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_fingerprint_event_id is null then
    insert into henvalt.shopify_webhook_payload_fingerprints(
      shopify_connection_id, topic, token_hash, payload_sha256, webhook_event_id
    ) values (
      v_connection_id, p_topic, p_ingress_token_hash, v_payload_sha256, v_ingest.webhook_id
    )
    on conflict (shopify_connection_id, topic, token_hash, payload_sha256) do nothing;

    select fp.webhook_event_id
      into v_fingerprint_event_id
      from henvalt.shopify_webhook_payload_fingerprints fp
     where fp.shopify_connection_id = v_connection_id
       and fp.topic = p_topic
       and fp.token_hash = p_ingress_token_hash
       and fp.payload_sha256 = v_payload_sha256;

    if v_fingerprint_event_id is distinct from v_ingest.webhook_id then
      raise exception 'SHOPIFY_WEBHOOK_FINGERPRINT_BINDING_CONFLICT'
        using errcode = '55000';
    end if;
  elsif v_fingerprint_event_id is distinct from v_ingest.webhook_id then
    raise exception 'SHOPIFY_WEBHOOK_FINGERPRINT_EVENT_MISMATCH'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, true, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
),
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_payload jsonb;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or nullif(btrim(p_topic), '') is null
     or nullif(btrim(p_delivery_id), '') is null
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_payload := convert_from(decode(p_raw_body_base64, 'base64'), 'UTF8')::jsonb;
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold a row lock through durable ingestion so disconnect/revocation cannot
  -- race between identity resolution and event persistence. The topic-scoped
  -- capability digest is globally unique, so this resolves at most one connection.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      p_delivery_id,
      p_topic,
      'shopify-connection:' || v_connection_id::text || ':' || p_delivery_id,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, v_ingest.is_duplicate, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
),
  webhook_event_id uuid not null references henvalt.webhook_events(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (shopify_connection_id, topic, token_hash, payload_sha256)
);

revoke all on table henvalt.shopify_webhook_payload_fingerprints
  from public, anon, authenticated, service_role;

-- Capability-resolved identity in trusted server metadata takes precedence
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_payload jsonb;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or nullif(btrim(p_topic), '') is null
     or nullif(btrim(p_delivery_id), '') is null
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_payload := convert_from(decode(p_raw_body_base64, 'base64'), 'UTF8')::jsonb;
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold a row lock through durable ingestion so disconnect/revocation cannot
  -- race between identity resolution and event persistence. The topic-scoped
  -- capability digest is globally unique, so this resolves at most one connection.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      p_delivery_id,
      p_topic,
      'shopify-connection:' || v_connection_id::text || ':' || p_delivery_id,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, v_ingest.is_duplicate, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
 then
    return false;
  end if;

  if not exists (
    select 1 from henvalt.shopify_webhook_ingress_capabilities cap
    join henvalt.shopify_connections sc
      on sc.id = cap.shopify_connection_id
     and sc.tenant_id = cap.tenant_id
    where cap.shopify_connection_id = p_connection_id
      and cap.tenant_id = p_tenant_id
      and cap.topic = p_topic
      and cap.token_hash = p_current_token_hash
      and sc.active = true
  ) then
    return false;
  end if;

  delete from henvalt.shopify_webhook_ingress_capabilities cap
   where cap.shopify_connection_id = p_connection_id
     and cap.tenant_id = p_tenant_id
     and cap.topic = p_topic
     and cap.token_hash <> p_current_token_hash;

  return true;
end;
$function$;

revoke all on function henvalt.retire_shopify_webhook_ingress_capabilities_v1(uuid,uuid,text,text)
  from public, anon, authenticated;
grant execute on function henvalt.retire_shopify_webhook_ingress_capabilities_v1(uuid,uuid,text,text)
  to service_role;

-- Exact-body replay fingerprints are scoped to the active capability epoch.
-- The raw body is authenticated by Shopify HMAC before this RPC; only its
-- SHA-256 digest is retained. Rotating the per-install capability creates a
-- new epoch, so a later OAuth installation can legitimately emit the same
-- lifecycle payload again without accepting an old capability.
create table if not exists henvalt.shopify_webhook_payload_fingerprints (
  shopify_connection_id uuid not null references henvalt.shopify_connections(id) on delete cascade,
  topic text not null check (topic in (
    'orders/create','orders/updated','orders/paid','orders/cancelled',
    'refunds/create','order_transactions/create','checkouts/create',
    'checkouts/update','carts/create','carts/update',
    'customers_email_marketing_consent/update','app/uninstalled'
  )),
  token_hash text not null check (token_hash ~ '^[0-9a-f]{64}
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_bytes bytea;
  v_raw_payload jsonb;
  v_payload_sha256 text;
  v_effective_source_event_id text;
  v_effective_idempotency_key text;
  v_existing_source_event_id text;
  v_existing_idempotency_key text;
  v_existing_event_id uuid;
  v_existing_topic text;
  v_existing_payload jsonb;
  v_existing_connection_id uuid;
  v_fingerprint_event_id uuid;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or p_topic not in (
       'orders/create','orders/updated','orders/paid','orders/cancelled',
       'refunds/create','order_transactions/create','checkouts/create',
       'checkouts/update','carts/create','carts/update',
       'customers_email_marketing_consent/update','app/uninstalled'
     )
     or nullif(btrim(p_delivery_id), '') is null
     or length(p_delivery_id) > 200
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_bytes := decode(p_raw_body_base64, 'base64');
    v_raw_payload := convert_from(v_raw_bytes, 'UTF8')::jsonb;
    v_payload_sha256 := encode(extensions.digest(v_raw_bytes, 'sha256'), 'hex');
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload
     or v_payload_sha256 !~ '^[0-9a-f]{64}$' then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold connection/tenant identity stable through durable ingestion.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
    join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Serialize identical bodies for this exact connection/topic/capability
  -- epoch. This closes the changed-delivery-ID replay gap without trusting
  -- any unsigned Shopify delivery/event ID header.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_connection_id::text || ':' || p_topic || ':' ||
      p_ingress_token_hash || ':' || v_payload_sha256,
      0
    )
  );

  select fp.webhook_event_id, w.source_event_id, w.idempotency_key
    into v_fingerprint_event_id, v_existing_source_event_id, v_existing_idempotency_key
    from henvalt.shopify_webhook_payload_fingerprints fp
    join henvalt.webhook_events w on w.id = fp.webhook_event_id
   where fp.shopify_connection_id = v_connection_id
     and fp.topic = p_topic
     and fp.token_hash = p_ingress_token_hash
     and fp.payload_sha256 = v_payload_sha256
   for update of fp, w;

  if found then
    v_effective_source_event_id := v_existing_source_event_id;
    v_effective_idempotency_key := v_existing_idempotency_key;
  else
    v_effective_source_event_id :=
      'shopify-connection:' || v_connection_id::text || ':' || p_topic || ':delivery:' || p_delivery_id;
    v_effective_idempotency_key :=
      'shopify-connection:' || v_connection_id::text || ':' || p_topic || ':' || p_delivery_id;

    -- Reusing one delivery ID for different content is an identity conflict,
    -- not a retry. Never merge it into an earlier webhook row.
    select w.id, w.topic, w.payload, w.shopify_connection_id
      into v_existing_event_id, v_existing_topic, v_existing_payload, v_existing_connection_id
      from henvalt.webhook_events w
     where w.tenant_id = v_tenant_id
       and w.source = 'shopify'
       and (
         w.source_event_id = v_effective_source_event_id
         or w.idempotency_key = v_effective_idempotency_key
       )
     order by w.received_at desc
     limit 1
     for update;

    if found and (
      v_existing_topic is distinct from p_topic
      or v_existing_payload is distinct from p_payload
      or v_existing_connection_id is distinct from v_connection_id
    ) then
      return query select 409, 'delivery_identity_conflict', v_tenant_id,
        null::uuid, null::uuid, null::henvalt.job_status, true, false,
        null::text, null::uuid;
      return;
    end if;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      v_effective_source_event_id,
      p_topic,
      v_effective_idempotency_key,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'shopify_payload_sha256', v_payload_sha256,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_fingerprint_event_id is null then
    insert into henvalt.shopify_webhook_payload_fingerprints(
      shopify_connection_id, topic, token_hash, payload_sha256, webhook_event_id
    ) values (
      v_connection_id, p_topic, p_ingress_token_hash, v_payload_sha256, v_ingest.webhook_id
    )
    on conflict (shopify_connection_id, topic, token_hash, payload_sha256) do nothing;

    select fp.webhook_event_id
      into v_fingerprint_event_id
      from henvalt.shopify_webhook_payload_fingerprints fp
     where fp.shopify_connection_id = v_connection_id
       and fp.topic = p_topic
       and fp.token_hash = p_ingress_token_hash
       and fp.payload_sha256 = v_payload_sha256;

    if v_fingerprint_event_id is distinct from v_ingest.webhook_id then
      raise exception 'SHOPIFY_WEBHOOK_FINGERPRINT_BINDING_CONFLICT'
        using errcode = '55000';
    end if;
  elsif v_fingerprint_event_id is distinct from v_ingest.webhook_id then
    raise exception 'SHOPIFY_WEBHOOK_FINGERPRINT_EVENT_MISMATCH'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, true, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
),
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_payload jsonb;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or nullif(btrim(p_topic), '') is null
     or nullif(btrim(p_delivery_id), '') is null
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_payload := convert_from(decode(p_raw_body_base64, 'base64'), 'UTF8')::jsonb;
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold a row lock through durable ingestion so disconnect/revocation cannot
  -- race between identity resolution and event persistence. The topic-scoped
  -- capability digest is globally unique, so this resolves at most one connection.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      p_delivery_id,
      p_topic,
      'shopify-connection:' || v_connection_id::text || ':' || p_delivery_id,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, v_ingest.is_duplicate, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
),
  webhook_event_id uuid not null references henvalt.webhook_events(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (shopify_connection_id, topic, token_hash, payload_sha256)
);

revoke all on table henvalt.shopify_webhook_payload_fingerprints
  from public, anon, authenticated, service_role;

-- Capability-resolved identity in trusted server metadata takes precedence
-- over domain-only inference. It is checked against tenant, active state,
-- and exact shop domain before being persisted on the webhook row.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_domain text;
  v_match_count integer;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then
    return new;
  end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID'
        using errcode = '22023';
    end;
  end if;

  if new.shopify_connection_id is null and v_metadata_connection_id is not null then
    new.shopify_connection_id := v_metadata_connection_id;
  end if;

  if new.shopify_connection_id is not null then
    select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
      into v_match_count, v_connection_id, v_match_tenant_id
      from henvalt.shopify_connections sc
      join henvalt.tenants t on t.id = sc.tenant_id
     where sc.id = new.shopify_connection_id
       and lower(sc.shop_domain) = v_domain
       and sc.active = true
       and t.status = 'ACTIVE';

    if v_match_count <> 1
       or v_connection_id is distinct from new.shopify_connection_id
       or v_match_tenant_id is distinct from new.tenant_id then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH'
        using errcode = '23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but
  -- every new Shopify event must carry the exact connection resolved by the
  -- capability RPC. Never infer identity from shop_domain alone.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  raise exception 'SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED'
    using errcode = '23514';
  return new;
end;
$function$;

create or replace function henvalt.receive_shopify_webhook_capability_v1(
  p_ingress_token_hash text,
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb default '{}'::jsonb
)
returns table(
  http_status integer,
  result_status text,
  tenant_id uuid,
  webhook_id uuid,
  replay_job_id uuid,
  replay_job_status henvalt.job_status,
  is_duplicate boolean,
  should_process boolean,
  processing_status text,
  correlation_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_domain text;
  v_tenant_id uuid;
  v_connection_id uuid;
  v_correlation_id uuid;
  v_raw_payload jsonb;
  v_ingest record;
begin
  v_shop_domain := lower(btrim(coalesce(p_shop_domain, '')));

  if p_ingress_token_hash is null
     or p_ingress_token_hash !~ '^[0-9a-f]{64}$'
     or v_shop_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$'
     or nullif(btrim(p_topic), '') is null
     or nullif(btrim(p_delivery_id), '') is null
     or nullif(btrim(p_raw_body_base64), '') is null
     or p_payload is null then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  begin
    v_raw_payload := convert_from(decode(p_raw_body_base64, 'base64'), 'UTF8')::jsonb;
  exception when others then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end;

  if jsonb_typeof(v_raw_payload) is distinct from 'object'
     or v_raw_payload is distinct from p_payload then
    return query select 422, 'malformed_event', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  -- Hold a row lock through durable ingestion so disconnect/revocation cannot
  -- race between identity resolution and event persistence. The topic-scoped
  -- capability digest is globally unique, so this resolves at most one connection.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   join henvalt.shopify_webhook_ingress_capabilities cap
      on cap.shopify_connection_id = sc.id
     and cap.tenant_id = sc.tenant_id
     and cap.topic = p_topic
     and cap.token_hash = p_ingress_token_hash
   where lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE'
   for share of sc, t;

  if not found or v_connection_id is null or v_tenant_id is null then
    return query select 404, 'unknown_connection', null::uuid, null::uuid,
      null::uuid, null::henvalt.job_status, null::boolean, null::boolean,
      null::text, null::uuid;
    return;
  end if;

  if coalesce(p_metadata->>'correlation_id', '') ~*
     '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_correlation_id := (p_metadata->>'correlation_id')::uuid;
  else
    v_correlation_id := gen_random_uuid();
  end if;

  select *
    into v_ingest
    from henvalt.ingest_shopify_webhook_with_replay_job(
      v_tenant_id,
      'shopify',
      p_delivery_id,
      p_topic,
      'shopify-connection:' || v_connection_id::text || ':' || p_delivery_id,
      p_payload,
      coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'shop_domain', v_shop_domain,
        'shopify_connection_id', v_connection_id,
        'shopify_webhook_id', p_delivery_id,
        'shopify_topic', p_topic,
        'correlation_id', v_correlation_id,
        'ingress_hmac_verified', true,
        'hmac_verifier', 'shopify_edge_function'
      )
    );

  if not found or v_ingest.webhook_id is null then
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED'
      using errcode = '55000';
  end if;

  if v_ingest.processing_status = 'PROCESSED' then
    return query select 200, 'duplicate', v_tenant_id, v_ingest.webhook_id,
      null::uuid, null::henvalt.job_status, v_ingest.is_duplicate, false,
      v_ingest.processing_status, v_correlation_id;
    return;
  end if;

  if v_ingest.replay_job_id is null or v_ingest.replay_job_status not in (
    'QUEUED'::henvalt.job_status, 'CLAIMED'::henvalt.job_status,
    'RUNNING'::henvalt.job_status, 'RETRY_WAIT'::henvalt.job_status
  ) then
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE'
      using errcode = '55000';
  end if;

  return query select 200,
    case when v_ingest.is_duplicate then 'replay_accepted' else 'accepted' end,
    v_tenant_id, v_ingest.webhook_id, v_ingest.replay_job_id,
    v_ingest.replay_job_status, v_ingest.is_duplicate, v_ingest.should_process,
    v_ingest.processing_status, v_correlation_id;
end;
$function$;

revoke all on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) from public, anon, authenticated;
grant execute on function henvalt.receive_shopify_webhook_capability_v1(
  text,text,text,text,text,jsonb,jsonb
) to service_role;
