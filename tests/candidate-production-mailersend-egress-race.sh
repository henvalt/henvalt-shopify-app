#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL is required}"

psql_cmd=(psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -At)
tmpdir="$(mktemp -d)"
writer_pid=""
egress_pid=""
cleanup() {
  [[ -n "$writer_pid" ]] && kill "$writer_pid" 2>/dev/null || true
  [[ -n "$egress_pid" ]] && kill "$egress_pid" 2>/dev/null || true
  rm -rf "$tmpdir"
}
trap cleanup EXIT

tenant="00000000-0000-0000-0000-000000000001"
customer="00000000-0000-0000-0000-000000000002"
opportunity="00000000-0000-0000-0000-000000000003"
request="00000000-0000-0000-0000-000000000005"
email="production-egress-race@example.test"

"${psql_cmd[@]}" <<SQL
INSERT INTO henvalt.customers (id, tenant_id, shopify_customer_id, email, email_consent)
VALUES ('$customer', '$tenant', 'shopify-customer-1', '$email', true);
INSERT INTO henvalt.opportunities (id, tenant_id, customer_id)
VALUES ('$opportunity', '$tenant', '$customer');
INSERT INTO henvalt.shopify_connections (tenant_id, shop_domain, active)
VALUES ('$tenant', 'race-test.myshopify.com', true);
INSERT INTO henvalt.delivery_requests (
  id, tenant_id, opportunity_id, recipient_reference, status,
  provider_claimed_at, channel, provider
) VALUES (
  '$request', '$tenant', '$opportunity', '$email', 'UNKNOWN',
  NULL, 'EMAIL', 'mailersend'
)
ON CONFLICT (id) DO UPDATE SET
  tenant_id=EXCLUDED.tenant_id,
  opportunity_id=EXCLUDED.opportunity_id,
  recipient_reference=EXCLUDED.recipient_reference,
  status='UNKNOWN',
  provider_claimed_at=NULL,
  channel='EMAIL',
  provider='mailersend';
SQL

wait_for_marker() {
  local file="$1" marker="$2"
  for _ in $(seq 1 100); do
    if grep -q "$marker" "$file" 2>/dev/null; then return 0; fi
    sleep 0.05
  done
  echo "Timed out waiting for $marker" >&2
  cat "$file" >&2 || true
  return 1
}

call_egress() {
  "${psql_cmd[@]}" -c "SELECT henvalt.get_mailersend_token_for_delivery('$tenant', '$request');"
}

# 1. Revocation gets the shared identity lock first. The token RPC must wait,
# then reject against the committed consent=false row.
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'REVOCATION_LOCK_HELD';"
  printf "UPDATE henvalt.customers SET email_consent=false WHERE id='%s';\n" "$customer"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/revoke-first.log" 2>&1 &
writer_pid=$!
wait_for_marker "$tmpdir/revoke-first.log" "REVOCATION_LOCK_HELD"

set +e
result="$(call_egress 2>&1)"
status=$?
set -e
wait "$writer_pid"
writer_pid=""
if [[ "$status" -eq 0 ]] || ! grep -q "DELIVERY_PROVIDER_ATTEMPT_ALREADY_CLAIMED_OR_UNAUTHORIZED" <<<"$result"; then
  echo "Production token RPC did not reject after serialized consent revocation:" >&2
  echo "$result" >&2
  exit 1
fi

# 2. Token RPC gets the identity and customer locks first. A consent writer
# cannot acquire the same identity lock until the token RPC transaction ends.
"${psql_cmd[@]}" -c "UPDATE henvalt.customers SET email_consent=true WHERE id='$customer'; UPDATE henvalt.delivery_requests SET provider_claimed_at=NULL WHERE id='$request';"
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.get_mailersend_token_for_delivery('%s', '%s');\n" "$tenant" "$request"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/egress-first.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/egress-first.log" "PRODUCTION_EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'REVOCATION_WRITER_ACQUIRED';"
  printf "UPDATE henvalt.customers SET email_consent=false WHERE id='%s';\n" "$customer"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/revoke-after.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "REVOCATION_WRITER_ACQUIRED" "$tmpdir/revoke-after.log" 2>/dev/null; then
  echo "Consent writer bypassed the production token RPC lock" >&2
  cat "$tmpdir/revoke-after.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "REVOCATION_WRITER_ACQUIRED" "$tmpdir/revoke-after.log"

# 3. Active suppression obtains the identity lock first; token RPC must reject.
"${psql_cmd[@]}" -c "UPDATE henvalt.customers SET email_consent=true WHERE id='$customer'; UPDATE henvalt.delivery_requests SET provider_claimed_at=NULL WHERE id='$request'; UPDATE henvalt.mailersend_email_usage_reservations SET state='RELEASED', updated_at=now() WHERE tenant_id='$tenant' AND delivery_request_id='$request' AND state='RESERVED';"
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'SUPPRESSION_LOCK_HELD';"
  printf "INSERT INTO henvalt.email_suppressions (tenant_id, customer_id, email_normalized, active) VALUES ('%s', '%s', '%s', true);\n" "$tenant" "$customer" "$email"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/suppression-first.log" 2>&1 &
writer_pid=$!
wait_for_marker "$tmpdir/suppression-first.log" "SUPPRESSION_LOCK_HELD"

set +e
result="$(call_egress 2>&1)"
status=$?
set -e
wait "$writer_pid"
writer_pid=""
if [[ "$status" -eq 0 ]] || ! grep -q "DELIVERY_PROVIDER_ATTEMPT_ALREADY_CLAIMED_OR_UNAUTHORIZED" <<<"$result"; then
  echo "Production token RPC did not reject after serialized suppression:" >&2
  echo "$result" >&2
  exit 1
fi

# 4. Shopify privacy erasure obtains all identity locks, deletes the customer,
# then commits. Token RPC must fail closed when it re-reads the customer row.
"${psql_cmd[@]}" -c "DELETE FROM henvalt.email_suppressions WHERE tenant_id='$tenant'; UPDATE henvalt.delivery_requests SET provider_claimed_at=NULL WHERE id='$request';"
{
  printf "SELECT henvalt.redact_shopify_customer_data('%s', 'shopify-customer-1', '%s');\n" "$tenant" "$email"
} | "${psql_cmd[@]}" >"$tmpdir/redaction-first.log" 2>&1 &
writer_pid=$!
wait_for_marker "$tmpdir/redaction-first.log" "REDACTION_LOCK_HELD"

set +e
result="$(call_egress 2>&1)"
status=$?
set -e
wait "$writer_pid"
writer_pid=""
if [[ "$status" -eq 0 ]] || ! grep -q "DELIVERY_CUSTOMER_NOT_FOUND" <<<"$result"; then
  echo "Production token RPC did not reject after serialized privacy erasure:" >&2
  echo "$result" >&2
  exit 1
fi

echo "PASS: production token RPC serializes consent revocation, suppression, and privacy erasure against provider-token release."

# 5. The strict Edge handler uses a SESSION advisory lock. The provider claim
# transaction commits before the simulated HTTP handoff, but the session lock
# must remain held until the handoff finishes. A suppression writer must not
# commit in that post-COMMIT interval.
"${psql_cmd[@]}" -c "
INSERT INTO henvalt.customers (id, tenant_id, shopify_customer_id, email, email_consent)
VALUES ('$customer', '$tenant', 'shopify-customer-1', '$email', true)
ON CONFLICT (id) DO UPDATE SET email='$email', email_consent=true;
UPDATE henvalt.opportunities SET customer_id='$customer'
 WHERE id='$opportunity' AND tenant_id='$tenant';
DELETE FROM henvalt.email_suppressions WHERE tenant_id='$tenant';
UPDATE henvalt.delivery_requests
   SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
"

{
  printf '%s\n' "SELECT pg_advisory_lock(hashtextextended('henvalt:customer-communication:$tenant:$email', 0));"
  printf '%s\n' "BEGIN;"
  printf '%s\n' "SELECT henvalt.get_mailersend_token_for_delivery('$tenant', '$request');"
  printf '%s\n' "COMMIT;"
  printf '%s\n' "SELECT 'SESSION_EGRESS_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "SELECT pg_advisory_unlock(hashtextextended('henvalt:customer-communication:$tenant:$email', 0));"
} | "${psql_cmd[@]}" >"$tmpdir/session-egress-first.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/session-egress-first.log" "SESSION_EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf '%s\n' "SELECT henvalt.lock_customer_communication_identity('$tenant', '$email');"
  printf '%s\n' "SELECT 'SESSION_SUPPRESSION_WRITER_ACQUIRED';"
  printf '%s\n' "INSERT INTO henvalt.email_suppressions (tenant_id, customer_id, email_normalized, active) VALUES ('$tenant', '$customer', '$email', true);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/session-suppression-after.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "SESSION_SUPPRESSION_WRITER_ACQUIRED" "$tmpdir/session-suppression-after.log" 2>/dev/null; then
  echo "Suppression writer crossed the committed-claim / in-flight HTTP handoff interval" >&2
  cat "$tmpdir/session-suppression-after.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "SESSION_SUPPRESSION_WRITER_ACQUIRED" "$tmpdir/session-suppression-after.log"

echo "PASS: production token claim and strict session-level egress lock serialize suppression through provider handoff."

# No provider request was made in this simulation; release the test-only slot.
"${psql_cmd[@]}" -c "UPDATE henvalt.mailersend_email_usage_reservations SET state='RELEASED', updated_at=now() WHERE tenant_id='$tenant' AND delivery_request_id='$request' AND state='RESERVED';"

# 6. Direct service-role billing writes are preserved, but the BEFORE trigger
# takes the exclusive tenant key. The sender holds a shared session lock across
# the committed claim and provider handoff, so the write must wait.
"${psql_cmd[@]}" -c "
UPDATE henvalt.customers SET email_consent=true WHERE id='$customer';
DELETE FROM henvalt.email_suppressions WHERE tenant_id='$tenant';
UPDATE henvalt.billing_accounts SET status='ACTIVE' WHERE tenant_id='$tenant';
UPDATE henvalt.delivery_requests
   SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
"

{
  printf "SELECT pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-tenant:%s', 0));\n" "$tenant"
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.get_mailersend_token_for_delivery('%s', '%s');\n" "$tenant" "$request"
  printf '%s\n' "COMMIT;"
  printf '%s\n' "SELECT 'TENANT_EGRESS_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf "SELECT pg_advisory_unlock_shared(hashtextextended('henvalt:mailer-send-tenant:%s', 0));\n" "$tenant"
} | "${psql_cmd[@]}" >"$tmpdir/tenant-egress-first.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/tenant-egress-first.log" "TENANT_EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf '%s\n' "UPDATE henvalt.billing_accounts SET status='CANCELLED' WHERE tenant_id='$tenant';"
  printf '%s\n' "SELECT 'TENANT_SETTINGS_WRITER_ACQUIRED';"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/tenant-settings-after.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "TENANT_SETTINGS_WRITER_ACQUIRED" "$tmpdir/tenant-settings-after.log" 2>/dev/null; then
  echo "Tenant eligibility writer crossed the in-flight MailerSend handoff" >&2
  cat "$tmpdir/tenant-settings-after.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "TENANT_SETTINGS_WRITER_ACQUIRED" "$tmpdir/tenant-settings-after.log"

echo "PASS: direct billing-table writes serialize against the in-flight provider handoff."

# No provider request was made in this simulation; release the test-only slot.
"${psql_cmd[@]}" -c "UPDATE henvalt.mailersend_email_usage_reservations SET state='RELEASED', updated_at=now() WHERE tenant_id='$tenant' AND delivery_request_id='$request' AND state='RESERVED';"


# 7. Jurisdiction policies are global, not tenant-scoped. The BEFORE trigger
# takes the exclusive global key; the strict sender holds its shared session
# lock across provider handoff, so a policy change cannot commit in that window.
"${psql_cmd[@]}" -c "
UPDATE henvalt.customers SET email_consent=true WHERE id='$customer';
DELETE FROM henvalt.email_suppressions WHERE tenant_id='$tenant';
UPDATE henvalt.billing_accounts SET status='ACTIVE' WHERE tenant_id='$tenant';
UPDATE henvalt.delivery_requests
   SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
"

{
  printf '%s\n' "SELECT pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-global-eligibility', 0));"
  printf "SELECT pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-tenant:%s', 0));\n" "$tenant"
  printf "SELECT pg_advisory_lock(hashtextextended('henvalt:customer-communication:%s:%s', 0));\n" "$tenant" "$email"
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.get_mailersend_token_for_delivery('%s', '%s');\n" "$tenant" "$request"
  printf '%s\n' "COMMIT;"
  printf '%s\n' "SELECT 'GLOBAL_POLICY_EGRESS_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf "SELECT pg_advisory_unlock(hashtextextended('henvalt:customer-communication:%s:%s', 0));\n" "$tenant" "$email"
  printf "SELECT pg_advisory_unlock_shared(hashtextextended('henvalt:mailer-send-tenant:%s', 0));\n" "$tenant"
  printf '%s\n' "SELECT pg_advisory_unlock_shared(hashtextextended('henvalt:mailer-send-global-eligibility', 0));"
} | "${psql_cmd[@]}" >"$tmpdir/global-policy-egress-first.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/global-policy-egress-first.log" "GLOBAL_POLICY_EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf '%s\n' "UPDATE henvalt.communication_jurisdiction_policies SET enabled=false WHERE country_code='US';"
  printf '%s\n' "UPDATE henvalt.country_code_registry SET enabled=false WHERE country_code='US';"
  printf '%s\n' "SELECT 'GLOBAL_POLICY_WRITER_ACQUIRED';"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/global-policy-writer-after.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "GLOBAL_POLICY_WRITER_ACQUIRED" "$tmpdir/global-policy-writer-after.log" 2>/dev/null; then
  echo "Jurisdiction policy writer crossed the in-flight MailerSend handoff" >&2
  cat "$tmpdir/global-policy-writer-after.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "GLOBAL_POLICY_WRITER_ACQUIRED" "$tmpdir/global-policy-writer-after.log"

echo "PASS: global jurisdiction-policy writers serialize against the in-flight provider handoff."


# 8. Monthly email usage must reserve capacity atomically across concurrent
# sends to different recipients. No provider request is made by this test.
"${psql_cmd[@]}" -c "
UPDATE henvalt.billing_accounts SET status='ACTIVE', monthly_email_limit=1
 WHERE tenant_id='$tenant';
UPDATE henvalt.delivery_requests SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
DELETE FROM henvalt.email_usage_measurements;
DELETE FROM henvalt.mailersend_email_usage_reservations;
UPDATE henvalt.delivery_requests
   SET status='UNKNOWN', provider_claimed_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
INSERT INTO henvalt.delivery_requests(
  id,tenant_id,opportunity_id,recipient_reference,status,channel,provider
) VALUES (
  '00000000-0000-0000-0000-000000000017',
  '$tenant','$opportunity','second-reservation@example.test','UNKNOWN','EMAIL','mailersend'
) ON CONFLICT(id) DO NOTHING;
"
{
  "${psql_cmd[@]}" -c "SELECT henvalt.reserve_mailersend_email_usage_slot('$tenant','$request');" >"$tmpdir/reserve-a.log" 2>&1
} &
reserve_a_pid=$!
{
  "${psql_cmd[@]}" -c "SELECT henvalt.reserve_mailersend_email_usage_slot('$tenant','00000000-0000-0000-0000-000000000017');" >"$tmpdir/reserve-b.log" 2>&1
} &
reserve_b_pid=$!
wait "$reserve_a_pid"
wait "$reserve_b_pid"
reserved_true_count=$(grep -h -c '^t$' "$tmpdir/reserve-a.log" "$tmpdir/reserve-b.log" | awk '{sum += $1} END {print sum+0}')
if [[ "$reserved_true_count" -ne 1 ]]; then
  echo "Concurrent monthly usage reservation admitted $reserved_true_count sends; expected exactly one" >&2
  cat "$tmpdir/reserve-a.log" "$tmpdir/reserve-b.log" >&2
  exit 1
fi
echo "PASS: concurrent monthly usage reservations admit exactly one send at a one-email limit."


# 9. PRODUCT_VIEWED is a browse-recovery eligibility input. Its canonical-event
# upsert must wait for the same tenant lock held during the provider handoff.
# The test uses two independent PostgreSQL sessions and never calls a provider.
{
  printf '%s\n' "SELECT pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-tenant:$tenant', 0));"
  printf '%s\n' "SELECT 'PRODUCT_VIEW_TENANT_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "SELECT pg_advisory_unlock_shared(hashtextextended('henvalt:mailer-send-tenant:$tenant', 0));"
} | "${psql_cmd[@]}" >"$tmpdir/product-view-lock-holder.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/product-view-lock-holder.log" "PRODUCT_VIEW_TENANT_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf '%s\n' "SELECT * FROM henvalt.upsert_canonical_event(
    '$tenant'::uuid, NULL::uuid, 'PRODUCT_VIEWED',
    'BROWSE'::henvalt.event_class, 'SHOPIFY_WEB_PIXEL',
    'product-view-race-1', 'shopify-customer-1', '$email',
    NULL::text, 'session-product-view-race', now(),
    NULL::numeric, NULL::character, '{}'::jsonb, '{}'::jsonb,
    'product-view-race-idempotency', NULL::uuid
  );"
  printf '%s\n' "SELECT 'PRODUCT_VIEW_EVENT_UPSERT_ACQUIRED';"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/product-view-upsert.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "PRODUCT_VIEW_EVENT_UPSERT_ACQUIRED" "$tmpdir/product-view-upsert.log" 2>/dev/null; then
  echo "PRODUCT_VIEWED upsert bypassed the tenant egress lock" >&2
  cat "$tmpdir/product-view-upsert.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "PRODUCT_VIEW_EVENT_UPSERT_ACQUIRED" "$tmpdir/product-view-upsert.log"
echo "PASS: PRODUCT_VIEWED canonical-event upsert waits for the in-flight tenant egress lock."


# 10. PAGE_VIEWED is a browse-recovery eligibility input. Its canonical-event
# upsert must wait for the same tenant lock held during the provider handoff.
# The test uses two independent PostgreSQL sessions and never calls a provider.
{
  printf '%s\n' "SELECT pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-tenant:$tenant', 0));"
  printf '%s\n' "SELECT 'PAGE_VIEW_TENANT_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "SELECT pg_advisory_unlock_shared(hashtextextended('henvalt:mailer-send-tenant:$tenant', 0));"
} | "${psql_cmd[@]}" >"$tmpdir/page-view-lock-holder.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/page-view-lock-holder.log" "PAGE_VIEW_TENANT_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf '%s\n' "SELECT * FROM henvalt.upsert_canonical_event(
    '$tenant'::uuid, NULL::uuid, 'PAGE_VIEWED',
    'BROWSE'::henvalt.event_class, 'SHOPIFY_WEB_PIXEL',
    'page-view-race-1', 'shopify-customer-1', '$email',
    NULL::text, 'session-page-view-race', now(),
    NULL::numeric, NULL::character, '{}'::jsonb, '{}'::jsonb,
    'page-view-race-idempotency', NULL::uuid
  );"
  printf '%s\n' "SELECT 'PAGE_VIEW_EVENT_UPSERT_ACQUIRED';"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/page-view-upsert.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "PAGE_VIEW_EVENT_UPSERT_ACQUIRED" "$tmpdir/page-view-upsert.log" 2>/dev/null; then
  echo "PAGE_VIEWED upsert bypassed the tenant egress lock" >&2
  cat "$tmpdir/page-view-upsert.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "PAGE_VIEW_EVENT_UPSERT_ACQUIRED" "$tmpdir/page-view-upsert.log"
echo "PASS: PAGE_VIEWED canonical-event upsert waits for the in-flight tenant egress lock."
