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
request="00000000-0000-0000-0000-000000000015"
attempt="00000000-0000-0000-0000-000000000016"
email="v2-egress-race@example.test"
claim="v2-race-claim-token"

# Reset the fixture to a valid claimed request before the suppression-first
# race. The preceding SQL acceptance block deliberately leaves it unclaimed.
"${psql_cmd[@]}" -c "
DELETE FROM henvalt.v2_test_suppressions WHERE tenant_id='$tenant' AND email_normalized='$email';
UPDATE henvalt.delivery_attempts
   SET claim_token_hash=encode(extensions.digest('$claim','sha256'),'hex'),
       fence_epoch=1,
       lease_expires_at=clock_timestamp()+interval '5 minutes',
       egress_started_at=NULL,
       state='PENDING'
 WHERE id='$attempt' AND tenant_id='$tenant';
UPDATE henvalt.delivery_requests
   SET status='PENDING',
       current_attempt_id='$attempt',
       provider_claim_epoch=1,
       provider_claimed_at=clock_timestamp(),
       provider_claim_expires_at=clock_timestamp()+interval '5 minutes',
       provider_claim_token_hash=encode(extensions.digest('$claim','sha256'),'hex'),
       provider_egress_started_at=NULL
 WHERE id='$request' AND tenant_id='$tenant';
"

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

call_v2_egress() {
  "${psql_cmd[@]}" -c "SELECT henvalt.begin_mailersend_delivery_egress_v2(
    '$tenant', '$request', '$attempt', '$claim', 1, NULL, NULL, NULL
  );"
}

# Case 1: suppression commits first. The v2 final-egress RPC must wait on the
# shared recipient key, then fail its final eligibility check.
{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'V2_SUPPRESSION_LOCK_HELD';"
  printf "INSERT INTO henvalt.v2_test_suppressions (tenant_id,email_normalized) VALUES ('%s','%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/suppression-first.log" 2>&1 &
writer_pid=$!
wait_for_marker "$tmpdir/suppression-first.log" "V2_SUPPRESSION_LOCK_HELD"

set +e
result="$(call_v2_egress 2>&1)"
status=$?
set -e
wait "$writer_pid"
writer_pid=""
if [[ "$status" -ne 0 ]] || [[ "$result" != "f" ]]; then
  echo "V2 final-egress RPC did not reject after serialized suppression:" >&2
  echo "$result" >&2
  exit 1
fi

# Reset the attempt. Case 2: egress linearizes first; a suppression writer must
# wait until the egress RPC transaction releases the shared recipient lock.
"${psql_cmd[@]}" -c "
DELETE FROM henvalt.v2_test_suppressions WHERE tenant_id='$tenant' AND email_normalized='$email';
UPDATE henvalt.delivery_attempts
   SET egress_started_at=NULL, state='PENDING'
 WHERE id='$attempt' AND tenant_id='$tenant';
UPDATE henvalt.delivery_requests
   SET provider_egress_started_at=NULL, status='PENDING',
       provider_claimed_at=clock_timestamp(),
       provider_claim_expires_at=clock_timestamp()+interval '5 minutes',
       provider_claim_token_hash=encode(extensions.digest('$claim','sha256'),'hex')
 WHERE id='$request' AND tenant_id='$tenant';
"

{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.begin_mailersend_delivery_egress_v2('%s','%s','%s','%s',1,NULL,NULL,NULL);\n" "$tenant" "$request" "$attempt" "$claim"
  printf '%s\n' "SELECT 'V2_EGRESS_LOCK_HELD';"
  printf '%s\n' "SELECT pg_sleep(1.5);"
  printf '%s\n' "COMMIT;"
} >"$tmpdir/egress-first.sql"
"${psql_cmd[@]}" -f "$tmpdir/egress-first.sql" >"$tmpdir/egress-first.log" 2>&1 &
egress_pid=$!
wait_for_marker "$tmpdir/egress-first.log" "V2_EGRESS_LOCK_HELD"

{
  printf '%s\n' "BEGIN;"
  printf "SELECT henvalt.lock_customer_communication_identity('%s', '%s');\n" "$tenant" "$email"
  printf '%s\n' "SELECT 'V2_SUPPRESSION_WRITER_ACQUIRED';"
  printf "INSERT INTO henvalt.v2_test_suppressions (tenant_id,email_normalized) VALUES ('%s','%s');\n" "$tenant" "$email"
  printf '%s\n' "COMMIT;"
} | "${psql_cmd[@]}" >"$tmpdir/suppression-after.log" 2>&1 &
writer_pid=$!
sleep 0.25
if grep -q "V2_SUPPRESSION_WRITER_ACQUIRED" "$tmpdir/suppression-after.log" 2>/dev/null; then
  echo "Suppression writer bypassed the v2 final-egress recipient lock" >&2
  cat "$tmpdir/suppression-after.log" >&2
  exit 1
fi

wait "$egress_pid"
egress_pid=""
wait "$writer_pid"
writer_pid=""
grep -q "V2_SUPPRESSION_WRITER_ACQUIRED" "$tmpdir/suppression-after.log"

echo "PASS: v2 final-egress and suppression writers serialize on the same tenant-recipient key."
