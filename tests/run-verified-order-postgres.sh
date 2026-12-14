#!/usr/bin/env bash
# Runs only against an ephemeral, socket-only cluster. Never accepts a database URL.
set -euo pipefail
if [[ $(id -u) == 0 ]]; then echo "Run as an unprivileged local user" >&2; exit 1; fi
if command -v pg_config >/dev/null; then PATH="$(pg_config --bindir):$PATH"; fi
for cmd in initdb pg_ctl psql; do command -v "$cmd" >/dev/null || { echo "Missing PostgreSQL executable: $cmd" >&2; exit 77; }; done
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
mkdir "$tmp/socket"
cleanup() { pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
unset PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGSERVICE PGSERVICEFILE PGPASSWORD PGPASSFILE PGOPTIONS
initdb -D "$tmp/data" -A trust -U postgres --no-locale >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/server.log" -o "-F -k $tmp/socket -c listen_addresses='' -p 5432" -w start >/dev/null
psql_local() { psql -X -h "$tmp/socket" -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
cd "$root"
psql_local -f tests/provider-send-interlock-postgres-bootstrap.sql
psql_local -f tests/verified-order-attribution-bootstrap.sql
psql_local -f supabase/migrations/202611210005_shopify_webhook_replay_enqueue.sql
psql_local -f supabase/migrations/202611210006_shopify_webhook_replay_load.sql
psql_local -f supabase/migrations/202611210007_shopify_webhook_single_roundtrip_ingress.sql
psql_local -f supabase/migrations/202611260005_capture_shopify_connection_at_ingress.sql
psql_local -f supabase/migrations/202611260006_propagate_connection_scope_metadata.sql
sed -n '/^create or replace function henvalt.capture_order_attribution_connection_scope()/,/^-- Re-evaluate attribution/{ /^-- Re-evaluate attribution/d; p; }' supabase/migrations/20261204120000_connection_scoped_attribution_and_privacy_export_guard.sql > "$tmp/attribution.sql"
test -s "$tmp/attribution.sql"
psql_local -f "$tmp/attribution.sql"
psql_local -f supabase/migrations/202612130002_canonical_event_idempotency_race.sql
psql_local -f supabase/migrations/202612140001_connection_scoped_dashboard_reporting.sql
psql_local -f supabase/migrations/202612140004_verified_order_projection_attribution.sql
psql_local -f tests/verified-order-attribution-acceptance.sql
echo "PASS targeted verified-order attribution and ledger acceptance"
