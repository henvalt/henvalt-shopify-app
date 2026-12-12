-- CANDIDATE ONLY. Locks down legacy tenant-wide Shopify erasure entry points.
-- Verified identical SECURITY DEFINER signatures and service_role grants in
-- staging and production on 2026-12-12. Apply only after caller review.
begin;

revoke all on function henvalt.redact_shopify_customer_data(uuid, text, text)
  from public, anon, authenticated, service_role;

revoke all on function henvalt.redact_shopify_shop_data(uuid)
  from public, anon, authenticated, service_role;

commit;
