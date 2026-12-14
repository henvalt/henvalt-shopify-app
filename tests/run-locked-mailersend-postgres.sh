#!/usr/bin/env bash
set -euo pipefail
if [[ $(id -u) == 0 ]]; then echo "Run as unprivileged local user" >&2; exit 1; fi
if ! command -v initdb >/dev/null && command -v pg_config >/dev/null; then PATH="$(pg_config --bindir):$PATH"; fi
for cmd in initdb pg_ctl psql; do command -v "$cmd" >/dev/null || { echo "Missing PostgreSQL executable: $cmd" >&2; exit 77; }; done
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
mkdir "$tmp/socket"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
cleanup() { pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
unset PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGSERVICE PGSERVICEFILE PGPASSWORD PGPASSFILE PGOPTIONS
initdb -D "$tmp/data" -A trust -U postgres --no-locale >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/server.log" -o "-F -k $tmp/socket -c listen_addresses=127.0.0.1 -p $port" -w start >/dev/null
psql_local() { psql -X -h "$tmp/socket" -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
cd "$root"
psql_local -f tests/recovery-lifecycle-bootstrap.sql
psql_local -f supabase/migrations/202612140002_recheck_recovery_sequence_eligibility.sql
psql_local -f tests/locked-mailersend-postgres-bootstrap.sql
psql_local -f supabase/migrations/202612140003_lock_mailersend_final_egress.sql
# Only the local fixture port is reachable by the script; no provider credentials.
env -i PATH="$PATH" HOME="$HOME" DENO_DIR="${DENO_DIR:-$HOME/.cache/deno}" HENVALT_FIXTURE_PORT="$port" deno run --allow-env --allow-net=127.0.0.1:"$port" tests/locked-mailersend-postgres-integration.mjs
