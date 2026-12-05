-- Per-connection Shopify webhook capability. Candidate only; do not apply
-- until the complete migration chain is validated against a faithful schema.
--
-- Shopify's body HMAC authenticates the body, not X-Shopify-Shop-Domain.
-- Each webhook destination therefore carries an unguessable per-connection
-- capability. Only its SHA-256 digest is persisted.

alter table henvalt.shopify_connections
  add column if not exists webhook_ingress_token_hash text,
  add column if not exists webhook_ingress_token_rotated_at timestamptz;

do $constraints$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'shopify_connections_webhook_ingress_token_hash_format'
      and conrelid = 'henvalt.shopify_connections'::regclass
  ) then
    alter table henvalt.shopify_connections
      add constraint shopify_connections_webhook_ingress_token_hash_format
      check (webhook_ingress_token_hash is null or webhook_ingress_token_hash ~ '^[0-9a-f]{64}$');
  end if;
end
$constraints$;

create unique index if not exists shopify_connections_webhook_ingress_token_hash_uidx
  on henvalt.shopify_connections(webhook_ingress_token_hash)
  where webhook_ingress_token_hash is not null;

-- Existing connection-scope trigger is retained, but a capability-resolved
-- connection ID in trusted server metadata takes precedence over domain-only
-- inference. The ID is checked against tenant, active state and exact domain.
create or replace function henvalt.capture_shopify_webhook_connection_scope()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, henvalt, pg_temp
as $function$
declare
  v_match_count integer;
  v_domain text;
  v_connection_id uuid;
  v_match_tenant_id uuid;
  v_metadata_connection_id uuid;
begin
  if new.source is distinct from 'shopify' then return new; end if;

  v_domain := lower(btrim(coalesce(new.metadata->>'shop_domain', '')));

  if nullif(new.metadata->>'shopify_connection_id', '') is not null then
    begin
      v_metadata_connection_id := (new.metadata->>'shopify_connection_id')::uuid;
    exception when others then
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_ID_INVALID' using errcode='22023';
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
      raise exception 'SHOPIFY_WEBHOOK_CONNECTION_SCOPE_MISMATCH' using errcode='23514';
    end if;

    new.metadata := coalesce(new.metadata, '{}'::jsonb)
      || jsonb_build_object('shopify_connection_id', new.shopify_connection_id);
    return new;
  end if;

  -- Historical unscoped rows may receive ordinary status updates, but cannot
  -- be assigned a connection during a replay without a trusted capability.
  if tg_op = 'UPDATE'
     and old.shopify_connection_id is null
     and new.received_at is not distinct from old.received_at
     and new.metadata->>'shop_domain' is not distinct from old.metadata->>'shop_domain'
  then
    return new;
  end if;

  if v_domain !~ '^[a-z0-9][a-z0-9-]*[.]myshopify[.]com$' then
    raise exception 'SHOPIFY_WEBHOOK_SHOP_DOMAIN_MISSING_OR_INVALID' using errcode='22023';
  end if;

  select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
    into v_match_count, v_connection_id, v_match_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   where lower(sc.shop_domain) = v_domain
     and sc.active = true
     and t.status = 'ACTIVE';

  if v_match_count <> 1 or v_match_tenant_id is distinct from new.tenant_id then
    raise exception 'SHOPIFY_WEBHOOK_CONNECTION_NOT_UNIQUE_OR_INACTIVE' using errcode='23514';
  end if;

  new.shopify_connection_id := v_connection_id;
  new.metadata := coalesce(new.metadata, '{}'::jsonb)
    || jsonb_build_object('shopify_connection_id', v_connection_id);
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
  v_match_count integer;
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

  -- Hold a row lock through durable ingestion so disconnect/revocation
  -- cannot race between identity resolution and event persistence.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   where sc.webhook_ingress_token_hash = p_ingress_token_hash
     and lower(sc.shop_domain) = v_shop_domain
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
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED' using errcode='55000';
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
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE' using errcode='55000';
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

  select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
    into v_match_count, v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   where sc.webhook_ingress_token_hash = p_ingress_token_hash
     and lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE';

  if v_match_count <> 1 or v_connection_id is null or v_tenant_id is null then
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
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED' using errcode='55000';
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
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE' using errcode='55000';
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

  -- Hold a row lock through durable ingestion so disconnect/revocation
  -- cannot race between identity resolution and event persistence.
  select sc.id, sc.tenant_id
    into v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   where sc.webhook_ingress_token_hash = p_ingress_token_hash
     and lower(sc.shop_domain) = v_shop_domain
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
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED' using errcode='55000';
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
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE' using errcode='55000';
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

  select count(*), (array_agg(sc.id))[1], (array_agg(sc.tenant_id))[1]
    into v_match_count, v_connection_id, v_tenant_id
    from henvalt.shopify_connections sc
    join henvalt.tenants t on t.id = sc.tenant_id
   where sc.webhook_ingress_token_hash = p_ingress_token_hash
     and lower(sc.shop_domain) = v_shop_domain
     and sc.active = true
     and t.status = 'ACTIVE';

  if v_match_count <> 1 or v_connection_id is null or v_tenant_id is null then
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
    raise exception 'SHOPIFY_WEBHOOK_DURABLE_INGEST_FAILED' using errcode='55000';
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
    raise exception 'SHOPIFY_WEBHOOK_REPLAY_JOB_NOT_ACTIVE' using errcode='55000';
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
