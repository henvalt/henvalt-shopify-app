#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL is required}"
psql_cmd=(psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -At)
tmpdir="$(mktemp -d)"
egress_pid=""
provider_pid=""
cleanup() {
  [[ -n "$egress_pid" ]] && kill "$egress_pid" 2>/dev/null || true
  [[ -n "$provider_pid" ]] && kill "$provider_pid" 2>/dev/null || true
  rm -rf "$tmpdir"
}
trap cleanup EXIT

# Same two-int advisory key is used by both the in-flight egress session and
# the revocation writer. The provider stub is intentionally independent of
# PostgreSQL and remains pending after its DB session is terminated.
{
  "${psql_cmd[@]}" -c "
    SELECT pg_backend_pid();
    SELECT pg_advisory_lock(918273, 645321);
    SELECT 'PROVIDER_STUB_PENDING';
    SELECT pg_sleep(30);
  "
} >"$tmpdir/provider-stub.log" 2>&1 &
egress_pid=$!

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

wait_for_marker "$tmpdir/provider-stub.log" "PROVIDER_STUB_PENDING"
# Independent provider stub: this process is not tied to the PostgreSQL backend.
(sleep 4; printf '%s\\n' "PROVIDER_STUB_RESOLVED" >"$tmpdir/provider-resolved.log") &
provider_pid=$!
backend_pid="$(head -n 1 "$tmpdir/provider-stub.log" | tr -d '[:space:]')"
if [[ ! "$backend_pid" =~ ^[0-9]+$ ]]; then
  echo "Could not resolve the PostgreSQL backend PID" >&2
  cat "$tmpdir/provider-stub.log" >&2
  exit 1
fi

terminated="$("${psql_cmd[@]}" -c "SELECT pg_terminate_backend($backend_pid);")"
if [[ "$terminated" != "t" ]]; then
  echo "Could not terminate the in-flight egress DB session" >&2
  exit 1
fi

# The independent provider stub must still be pending when the lock is gone.
if [[ -f "$tmpdir/provider-resolved.log" ]]; then
  echo "Provider stub resolved before the disconnect assertion" >&2
  exit 1
fi

# A revocation writer using the same exclusive advisory key can now proceed,
# even though the provider stub has not resolved. This is the failure window
# that makes a session-lock-only design insufficient after session loss.
"${psql_cmd[@]}" -c "
  SELECT pg_advisory_lock(918273, 645321);
  SELECT 'REVOCATION_WRITER_ACQUIRED';
  SELECT pg_advisory_unlock(918273, 645321);
" >"$tmpdir/revocation.log" 2>&1

grep -q "REVOCATION_WRITER_ACQUIRED" "$tmpdir/revocation.log"
if [[ -f "$tmpdir/provider-resolved.log" ]]; then
  echo "Expected revocation to acquire before provider stub resolution" >&2
  exit 1
fi

set +e
wait "$egress_pid"
egress_status=$?
set -e
egress_pid=""
if [[ "$egress_status" -eq 0 ]]; then
  echo "Expected the client attached to the terminated PostgreSQL backend to fail" >&2
  exit 1
fi
wait "$provider_pid"
provider_pid=""
grep -q "PROVIDER_STUB_RESOLVED" "$tmpdir/provider-resolved.log"
echo "PASS: PostgreSQL session loss releases the advisory lock while provider work remains pending; revocation can acquire first."
