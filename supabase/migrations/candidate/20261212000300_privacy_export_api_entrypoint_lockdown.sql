-- CANDIDATE ONLY — production API entry-point lockdown.
-- Review production callers and apply only through an approved migration window.
-- This migration intentionally contains no data mutation and no worker replacement.
begin;

revoke all on function henvalt.export_shopify_customer_data(uuid, text, text)
  from public, anon, authenticated, service_role;

commit;
