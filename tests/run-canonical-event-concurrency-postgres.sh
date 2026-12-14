#!/usr/bin/env bash
# A new socket-only PostgreSQL cluster per run. Never takes a remote database URL.
set -euo pipefail
if [[ $(id -u) == 0 ]]; then echo "Run as an unprivileged local user" >&2; exit 1; fi
if command -v pg_config >/dev/null; then PATH="$(pg_config --bindir):$PATH"; fi
for cmd in initdb pg_ctl psql; do command -v "$cmd" >/dev/null || { echo "Missing PostgreSQL executable: $cmd" >&2; exit 77; }; done
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
mkdir "$tmp/socket"
cleanup() { touch "$tmp/release"; pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
unset PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGSERVICE PGSERVICEFILE PGPASSWORD PGPASSFILE PGOPTIONS
initdb -D "$tmp/data" -A trust -U postgres --no-locale >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/server.log" -o "-F -k $tmp/socket -c listen_addresses='' -p 5432" -w start >/dev/null
psql_local() { psql -X -qAt -h "$tmp/socket" -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
cd "$root"
psql_local -f tests/canonical-event-concurrency-bootstrap.sql
psql_local -f supabase/migrations/202611260005_capture_shopify_connection_at_ingress.sql
psql_local -f supabase/migrations/202611260006_propagate_connection_scope_metadata.sql
psql_local -f tests/canonical-event-concurrency-receipts.sql
psql_local -f supabase/migrations/202612130002_canonical_event_idempotency_race.sql
export HENVALT_TEST_DIR="$tmp"
cat > "$tmp/first.sql" <<'SQL'
BEGIN;
SET LOCAL statement_timeout='30s';
SET ROLE service_role;
SELECT event_id::text || '|' || is_duplicate::text FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000021','checkouts/update','RECOVERABLE','shopify','delivery-a',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
\! touch "$HENVALT_TEST_DIR/ready"
\! for i in $(seq 1 200); do test -f "$HENVALT_TEST_DIR/release" && exit 0; sleep 0.1; done; exit 1
COMMIT;
SQL
psql_local -f "$tmp/first.sql" > "$tmp/first.out" & first_pid=$!
for i in $(seq 1 200); do test -f "$tmp/ready" && break; sleep 0.1; done
test -f "$tmp/ready"
cat > "$tmp/second.sql" <<'SQL'
SET statement_timeout='30s';
SET ROLE service_role;
SELECT event_id::text || '|' || is_duplicate::text FROM henvalt.upsert_canonical_event('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000021','checkouts/update','RECOVERABLE','shopify','delivery-a',NULL,NULL,NULL,NULL,'2026-12-01T00:00:00Z',NULL,NULL,'{"checkout":"fixture"}'::jsonb,'{}'::jsonb,'fixture-key',NULL);
SQL
PGAPPNAME=henvalt_fixture_second psql_local -f "$tmp/second.sql" > "$tmp/second.out" & second_pid=$!
blocked=false
for i in $(seq 1 100); do
  if [[ "$(psql_local -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='henvalt_fixture_second' AND wait_event_type='Lock'")" != "0" ]]; then blocked=true; break; fi
  sleep 0.1
done
touch "$tmp/release"
wait "$first_pid"
wait "$second_pid"
test "$blocked" = true
first="$(grep -E '^[0-9a-f-]{36}\|false$' "$tmp/first.out")"
second="$(grep -E '^[0-9a-f-]{36}\|true$' "$tmp/second.out")"
test "${first%|false}" = "${second%|true}"
echo "PASS two concurrent transactions converged on one canonical event"
psql_local -f tests/canonical-event-concurrency-acceptance.sql
echo "PASS canonical event PostgreSQL acceptance"
