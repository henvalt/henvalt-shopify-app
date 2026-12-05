#!/usr/bin/env bash
set -euo pipefail

: "${PGPASSWORD:?PGPASSWORD is required}"
PGHOST="${PGHOST:-localhost}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-postgres}"
PGDATABASE="${PGDATABASE:-henvalt_capability_test}"
export PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

call_ingress() {
  local delivery_id="$1"
  psql -X -v ON_ERROR_STOP=1 -At -F '|' -c "
    select http_status, result_status, webhook_id
      from henvalt.receive_shopify_webhook_capability_v1(
        repeat('f',64),
        'charlie.myshopify.com',
        'orders/create',
        '$delivery_id',
        'eyJpZCI6NTAwfQ==',
        '{\"id\":500}'::jsonb,
        '{}'::jsonb
      );
  "
}

call_ingress 'concurrent-delivery-a' >"$tmpdir/a" &
pid_a=$!
call_ingress 'concurrent-delivery-b' >"$tmpdir/b" &
pid_b=$!
wait "$pid_a"
wait "$pid_b"

IFS='|' read -r status_a result_a webhook_a <"$tmpdir/a"
IFS='|' read -r status_b result_b webhook_b <"$tmpdir/b"

[[ "$status_a" == "200" && "$status_b" == "200" ]]
[[ "$webhook_a" =~ ^[0-9a-f-]{36}$ && "$webhook_b" =~ ^[0-9a-f-]{36}$ ]]
[[ "$webhook_a" == "$webhook_b" ]]
[[ "$result_a" == "accepted" || "$result_a" == "replay_accepted" ]]
[[ "$result_b" == "accepted" || "$result_b" == "replay_accepted" ]]

count="$(psql -X -v ON_ERROR_STOP=1 -At -c "
  select count(*)
    from henvalt.webhook_events
   where shopify_connection_id='cccccccc-cccc-4ccc-8ccc-cccccccccccc'
     and topic='orders/create'
     and payload='{\"id\":500}'::jsonb;
")"
[[ "$count" == "1" ]]

printf 'Concurrent changed-ID deliveries converged on webhook %s (results: %s, %s)\n' "$webhook_a" "$result_a" "$result_b"
