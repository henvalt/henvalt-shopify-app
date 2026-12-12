-- CANDIDATE ONLY. Locks down legacy tenant-wide Shopify erasure entry points.
-- Verified identical SECURITY DEFINER signatures and service_role grants in
-- staging and production on 2026-12-12. Apply only after caller review.
begin;

revoke all on function henvalt.redact_shopify_customer_data(uuid, text, text)
  from public, anon, authenticated, service_role;

revoke all on function henvalt.redact_shopify_shop_data(uuid)
  from public, anon, authenticated, service_role;


-- Staging also contains a SECURITY DEFINER checked wrapper which calls the
-- legacy tenant-wide customer redactor. Production currently has no such
-- overload, so guard it conditionally to keep this candidate portable.
do $block$
begin
  if to_regprocedure('henvalt.redact_shopify_customer_data_checked(uuid,text,text)') is not null then
    execute 'revoke all on function henvalt.redact_shopify_customer_data_checked(uuid, text, text) from public, anon, authenticated, service_role';
  end if;
end
$block$;

commit;
