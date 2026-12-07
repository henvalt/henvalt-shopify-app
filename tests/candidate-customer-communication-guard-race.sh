#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL is required}"

psql_cmd=(psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -At)
tmpdir="$(mktemp -d)"
revoke_pid=""
egress_pid=""
suppression_pid=""
cleanup() {
  [[ -n "$revoke_pid" ]] && kill "$revoke_pid" 2>/dev/null || true
  [[ -n "$egress_pid" ]] && kill "$egress_pid" 2>/dev/null || true
  [[ -n "$suppression_pid" ]] && kill "$suppression_pid" 2>/dev/null || true
  rm -rf "$tmpdir"
}
trap cleanup EXIT

tenant="00000000-0000-0000-0000-000000000001"
customer="00000000-0000-0000-0000-000000000002"
opportunity="00000000-0000-0000-0000-000000000003"
intervention="00000000-0000-0000-0000-000000000004"
request="00000000-0000-0000-0000-000000000005"
email="guard-race@example.test"

"${psql_cmd[@]}" <<SQL
INSERT INTO henvalt.customers (id, tenant_id, email, email_consent)
VALUES ('$customer', '$tenant', '$email', true);
INSERT INTO henvalt.opportunities (id, tenant_id, customer_id)
VALUES ('$opportunity', '$tenant', '$customer');
INSERT INTO henvalt.recovery_interventions (id, tenant_id, status)
VALUES ('$intervention', '$tenant', 'SENDING');
INSERT INTO henvalt.delivery_requests (
  id, tenant_id, intervention_id, opportunity_id, recipient_reference,
  status, provider_claimed_at, channel, provider, generation_number
) VALUES (
  '$request', '$tenant', '$intervention', '$opportunity', '$email',
  'UNKNOWN', now(), 'EMAIL', 'mailersend', 1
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

# Case 1: consent revocation owns the identity lock first. Final egress must wait
# and then reject against the committed revoked-consent state.
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'REVOCATION_LOCK_HELD';"
  printf "UPDATE henvalt.customers SET email_consent=false WHERE id='%s';\n" "$customer"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/revocation.log" 2>&1 &
revoke_pid=$!
wait_for_marker "$tmpdir/revocation.log" "REVOCATION_LOCK_HELD"

set +e
revoke_result=$("${psql_cmd[@]}" -c "SELECT henvalt.mark_mailersend_provider_egress_started('$tenant', '$request');" 2>&1)
revoke_status=$?
set -e
wait "$revoke_pid"
revoke_pid=""
if [[ "$revoke_status" -eq 0 ]] || ! grep -q "DELIVERY_COMMUNICATION_NOT_ELIGIBLE" <<<"$revoke_result"; then
  echo "Final egress did not reject after serialized consent revocation:" >&2
  echo "$revoke_result" >&2
  exit 1
fi

# Case 2: final egress owns the identity + customer locks first. A revocation
# writer must remain blocked until the egress transaction completes.
"${psql_cmd[@]}" -c "UPDATE henvalt.customers SET email_consent=true WHERE id='$customer';"
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.mark_mailersend_provider_egress_started('%s', '%s');\n" "$tenant" "$request"
  printf '%s\n' "SELECT 'EGRESS_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/egress.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/egress.log" "EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'REVOCATION_WRITER_ACQUIRED';"
  printf "UPDATE henvalt.customers SET email_consent=false WHERE id='%s';\n" "$customer"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/writer.log" 2>&1 &
revoke_pid=$!
sleep 0.25
if grep -q "REVOCATION_WRITER_ACQUIRED" "$tmpdir/writer.log" 2>/dev/null; then
  echo "Consent writer bypassed the egress transaction lock" >&2
  cat "$tmpdir/writer.log" >&2
  exit 1
fi
wait "$egress_pid"
egress_pid=""
wait "$revoke_pid"
revoke_pid=""
grep -q "REVOCATION_WRITER_ACQUIRED" "$tmpdir/writer.log"

# Case 3: a suppression writer wins the identity lock first. Egress must wait
# and reject after the active suppression is committed.
"${psql_cmd[@]}" -c "UPDATE henvalt.customers SET email_consent=true WHERE id='$customer';"
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'SUPPRESSION_LOCK_HELD';"
  printf "INSERT INTO henvalt.email_suppressions (tenant_id, customer_id, email_normalized, active) VALUES ('%s', '%s', '%s', true);\n" "$tenant" "$customer" "$email"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/suppression.log" 2>&1 &
suppression_pid=$!
wait_for_marker "$tmpdir/suppression.log" "SUPPRESSION_LOCK_HELD"

set +e
suppression_result=$("${psql_cmd[@]}" -c "SELECT henvalt.mark_mailersend_provider_egress_started('$tenant', '$request');" 2>&1)
suppression_status=$?
set -e
wait "$suppression_pid"
suppression_pid=""
if [[ "$suppression_status" -eq 0 ]] || ! grep -q "DELIVERY_COMMUNICATION_NOT_ELIGIBLE" <<<"$suppression_result"; then
  echo "Final egress did not reject after serialized active suppression:" >&2
  echo "$suppression_result" >&2
  exit 1
fi

# Case 4: privacy erasure owns the identity lock, removes the customer and
# suppression, and commits before egress can inspect the recipient.
{
  printf '%s\n' "SELECT henvalt.redact_shopify_customer_data('$tenant', 'shopify-customer-1', '$email');"
} | "${psql_cmd[@]}" >"$tmpdir/redaction.log" 2>&1 &
suppression_pid=$!
wait_for_marker "$tmpdir/redaction.log" "REDACTION_LOCK_HELD"

set +e
redaction_result=$("${psql_cmd[@]}" -c "SELECT henvalt.mark_mailersend_provider_egress_started('$tenant', '$request');" 2>&1)
redaction_status=$?
set -e
set +e
wait "$suppression_pid"
redaction_call_status=$?
set -e
suppression_pid=""
if [[ "$redaction_call_status" -ne 0 ]]; then
  echo "Customer privacy erasure fixture failed:" >&2
  cat "$tmpdir/redaction.log" >&2
  exit 1
fi
if [[ "$redaction_status" -eq 0 ]] || ! grep -q "DELIVERY_CUSTOMER_NOT_FOUND" <<<"$redaction_result"; then
  echo "Final egress did not reject after serialized customer privacy erasure:" >&2
  echo "$redaction_result" >&2
  exit 1
fi

echo "PASS: consent revoke blocks/stops egress; egress serializes before later revoke; active suppression blocks egress; privacy erasure blocks egress."
