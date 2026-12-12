-- CANDIDATE ONLY. This is an emergency fail-closed guard, not the final
-- connection-scoped export implementation. Apply only in a disposable database
-- after reviewing the complete candidate chain. Do not deploy independently.
begin;

-- Stop the current tenant-wide export from being materialized into a single
-- store's privacy receipt. Keep the lease check and explicitly request review.
create or replace function henvalt.export_shopify_customer_data_with_lease(
  p_privacy_request_id uuid,
  p_lease_token uuid
)
returns jsonb
language plpgsql
security definer
set search_path = 'pg_catalog', 'henvalt', 'pg_temp'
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
    or v_request.tenant_id is null
  then
    raise exception 'privacy request lease is not current';
  end if;

  -- Remove any stale result from a previous attempt. Never call the legacy
  -- tenant-wide export function from this worker.
  update henvalt.shopify_privacy_requests
  set result_payload = null,
      result_expires_at = null
  where id = p_privacy_request_id
    and status = 'PROCESSING'
    and lease_token = p_lease_token
    and lease_expires_at > now();

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception 'privacy request lease expired while clearing export';
  end if;

  return jsonb_build_object(
    'found', false,
    'review_required', true,
    'reason', 'connection_scoped_customer_export_not_implemented'
  );
end;
$function$;

-- Keep the queue's disposition truthful: the fail-closed export is not a
-- missing customer; it is an export intentionally withheld pending safe scope.
create or replace function henvalt.process_shopify_privacy_queue(
  p_batch_size integer default 5,
  p_lease_seconds integer default 120
)
returns jsonb
language plpgsql
security definer
set search_path = 'henvalt', 'pg_temp'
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
          v_claim.id, v_claim.lease_token, 'REVIEW_REQUIRED',
          case
            when v_result->>'review_required' = 'true'
              then coalesce(v_result->>'reason', 'customer_export_requires_manual_review')
            when v_found then 'export_ready_for_secure_merchant_delivery'
            else 'customer_record_not_found'
          end
        );
        if not v_finished then raise exception 'privacy export lease lost'; end if;
        v_review_required := v_review_required + 1;

      elsif v_claim.topic = 'customers/redact' then
        v_result := henvalt.redact_shopify_customer_data_checked_with_lease(
          v_claim.id, v_claim.lease_token
        );
        v_matched := v_result->>'matched' = 'true';
        v_finished := henvalt.finish_shopify_privacy_request(
          v_claim.id, v_claim.lease_token,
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
            v_claim.id, v_claim.lease_token, 'REVIEW_REQUIRED',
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
    'processed', v_processed, 'completed', v_completed,
    'review_required', v_review_required, 'failed', v_failed,
    'finished_at', now()
  );
end;
$function$;

-- The legacy low-level exporter is SECURITY DEFINER and currently grants
-- EXECUTE to service_role. Remove the direct PostgREST/API entry point. The
-- postgres function owner retains implicit execution for controlled internal
-- maintenance; the privacy queue wrapper no longer calls this function.
revoke all on function henvalt.export_shopify_customer_data(uuid, text, text)
  from public, anon, authenticated, service_role;

commit;
