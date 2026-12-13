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

# Keep one real PostgreSQL backend open and idle while it owns the session lock.
# Use an interactive psql stream so the backend PID/lock marker is flushed
# before the connection is terminated (a multi-statement -c call buffers output
# until the complete command string finishes).
coproc EGRESS_PSQL { "${psql_cmd[@]}"; }
egress_pid="$EGRESS_PSQL_PID"
egress_out=${EGRESS_PSQL[0]}
egress_in=${EGRESS_PSQL[1]}

printf '%s\n' "SELECT pg_backend_pid();" >&"$egress_in"
if ! IFS= read -r -t 10 backend_pid <&"$egress_out"; then
  echo "Timed out waiting for PostgreSQL backend PID" >&2
  exit 1
fi
if [[ ! "$backend_pid" =~ ^[0-9]+$ ]]; then
  echo "Could not resolve the PostgreSQL backend PID: $backend_pid" >&2
  exit 1
fi

printf '%s\n' "SELECT 'EGRESS_LOCK_HELD' FROM (SELECT pg_advisory_lock(918273, 645321)) AS held;" >&"$egress_in"
if ! IFS= read -r -t 10 lock_marker <&"$egress_out" || [[ "$lock_marker" != "EGRESS_LOCK_HELD" ]]; then
  echo "Timed out acquiring the session advisory lock" >&2
  exit 1
fi

# Keep the backend actively executing a query while we terminate it. If the
# client were merely idle waiting for stdin, it would not notice backend death
# and the later wait could hang even though PostgreSQL had released the lock.
printf '%s\\n' "SELECT pg_sleep(30);" >&"$egress_in"

# Independent provider stub remains pending regardless of DB session death.
(sleep 4; printf '%s\n' "PROVIDER_STUB_RESOLVED" >"$tmpdir/provider-resolved.log") &
provider_pid=$!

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
