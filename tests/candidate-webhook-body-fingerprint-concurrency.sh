#!/usr/bin/env bash
set -euo pipefail

: "\${PGPASSWORD:?PGPASSWORD is required}"
PGHOST="\${PGHOST:-localhost}"
PGPORT="\${PGPORT:-5432}"
PGUSER="\${PGUSER:-postgres}"
PGDATABASE="\${PGDATABASE:-henvalt_capability_test}"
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

# Concurrent retries of one Webhook-Id must converge on one durable receipt.
call_ingress 'concurrent-delivery-same-id' >"$tmpdir/a" &
pid_a=$!
call_ingress 'concurrent-delivery-same-id' >"$tmpdir/b" &
pid_b=$!
wait "$pid_a"
wait "$pid_b"

IFS='|' read -r status_a result_a webhook_a <"$tmpdir/a"
IFS='|' read -r status_b result_b webhook_b <"$tmpdir/b"

[[ "$status_a" == "200" && "$status_b" == "200" ]]
[[ "$webhook_a" =~ ^[0-9a-f-]{36}$ && "$webhook_b" =~ ^[0-9a-f-]{36}$ ]]
[[ "$webhook_a" == "$webhook_b" ]]
[[ "$result_a" == "accepted" || "$result_a" == "replay_accepted" || "$result_a" == "duplicate" ]]
[[ "$result_b" == "accepted" || "$result_b" == "replay_accepted" || "$result_b" == "duplicate" ]]

receipt_count="$(psql -X -v ON_ERROR_STOP=1 -At -c "
  select count(*)
    from henvalt.shopify_webhook_delivery_receipts
   where shopify_connection_id='cccccccc-cccc-4ccc-8ccc-cccccccccccc'
     and delivery_id='concurrent-delivery-same-id';
")"
[[ "$receipt_count" == "1" ]]

# Same bytes under a different Webhook-Id must be accepted as a separate delivery.
distinct="$(call_ingress 'concurrent-delivery-distinct-id')"
IFS='|' read -r distinct_status distinct_result distinct_webhook <<<"$distinct"
[[ "$distinct_status" == "200" ]]
[[ "$distinct_webhook" =~ ^[0-9a-f-]{36}$ ]]
[[ "$distinct_webhook" != "$webhook_a" ]]
[[ "$distinct_result" == "accepted" || "$distinct_result" == "replay_accepted" ]]

count="$(psql -X -v ON_ERROR_STOP=1 -At -c "
  select count(*)
    from henvalt.shopify_webhook_delivery_receipts
   where shopify_connection_id='cccccccc-cccc-4ccc-8ccc-cccccccccccc'
     and payload_sha256=encode(extensions.digest(decode('eyJpZCI6NTAwfQ==','base64'),'sha256'),'hex');
")"
[[ "$count" == "2" ]]

printf 'Same delivery ID converged on %s; distinct delivery ID created %s (results: %s, %s, %s)\n' \
  "$webhook_a" "$distinct_webhook" "$result_a" "$result_b" "$distinct_result"
