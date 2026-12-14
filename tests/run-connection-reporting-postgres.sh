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
psql_local -f tests/connection-scoped-reporting-bootstrap.sql
psql_local -f supabase/migrations/202611210003_dashboard_confirmed_revenue_metrics.sql
psql_local -f supabase/migrations/202611220012_dashboard_net_revenue_series.sql
psql_local -f supabase/migrations/202611260001_dashboard_reporting_rpc_service_role_only.sql
psql_local -f tests/connection-scoped-reporting-baseline.sql
# Apply the existing attribution capture trigger from its canonical candidate migration.
sed -n '/^create or replace function henvalt.capture_order_attribution_connection_scope()/,/^-- Re-evaluate attribution/{ /^-- Re-evaluate attribution/d; p; }' supabase/migrations/20261204120000_connection_scoped_attribution_and_privacy_export_guard.sql > "$tmp/attribution.sql"
test -s "$tmp/attribution.sql"
psql_local -f "$tmp/attribution.sql"
psql_local -f supabase/migrations/202612140001_connection_scoped_dashboard_reporting.sql
psql_local -f supabase/migrations/202612140001_connection_scoped_dashboard_reporting.sql
psql_local -f tests/connection-scoped-reporting-acceptance.sql
psql_local -f tests/dashboard-reporting-rpc-grants-acceptance.sql
echo "PASS targeted PostgreSQL reporting migration replay and acceptance"
