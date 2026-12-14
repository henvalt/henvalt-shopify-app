#!/usr/bin/env bash
set -euo pipefail
if [[ $(id -u) == 0 ]]; then echo "Run as unprivileged local user" >&2; exit 1; fi
if ! command -v initdb >/dev/null && command -v pg_config >/dev/null; then PATH="$(pg_config --bindir):$PATH"; fi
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
psql_local -f tests/recovery-lifecycle-bootstrap.sql
psql_local -f supabase/migrations/202612140002_recheck_recovery_sequence_eligibility.sql
psql_local -f tests/recovery-lifecycle-acceptance.sql
# Race two calls for the same opportunity in two independent connections.
psql_local -c "DELETE FROM henvalt.recovery_sequences WHERE opportunity_id=fixture.id(51)"
psql_local -qAt -c "SELECT henvalt.create_recovery_sequence(fixture.id(51))" > "$tmp/a" & a=$!
psql_local -qAt -c "SELECT henvalt.create_recovery_sequence(fixture.id(51))" > "$tmp/b" & b=$!
wait "$a"; wait "$b"
cmp "$tmp/a" "$tmp/b"
test "$(psql_local -qAt -c "SELECT count(*) FROM henvalt.recovery_sequences WHERE opportunity_id=fixture.id(51)")" = 1
echo "PASS concurrent same-opportunity sequence creation"
