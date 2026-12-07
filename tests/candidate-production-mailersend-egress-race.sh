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
INSERT INTO henvalt.delivery_requests (
  id, tenant_id, opportunity_id, recipient_reference, status,
  provider_claimed_at, channel, provider
) VALUES (
  '$request', '$tenant', '$opportunity', '$email', 'UNKNOWN',
  NULL, 'EMAIL', 'mailersend'
);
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
"${psql_cmd[@]}" -c "UPDATE henvalt.customers SET email_consent=true WHERE id='$customer'; UPDATE henvalt.delivery_requests SET provider_claimed_at=NULL WHERE id='$request';"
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
