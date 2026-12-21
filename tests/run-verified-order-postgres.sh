#!/usr/bin/env bash
# Runs only against an ephemeral, loopback-only disposable cluster. Never accepts a database URL.
set -euo pipefail
if [[ $(id -u) == 0 ]]; then echo "Run as an unprivileged local user" >&2; exit 1; fi
if command -v pg_config >/dev/null; then PATH="$(pg_config --bindir):$PATH"; fi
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
psql_local -f supabase/migrations/202612140006_confirmed_attribution_write_boundary.sql
psql_local -f tests/verified-order-attribution-acceptance.sql
echo "PASS targeted verified-order attribution and ledger acceptance"
# Use the actual lease, tenant and projection wrapper definitions; no mocked guard.
psql_local -c 'ALTER TABLE henvalt.background_jobs ADD COLUMN IF NOT EXISTS lease_id uuid, ADD COLUMN IF NOT EXISTS lease_expires_at timestamptz'
psql_local -f supabase/migrations/202611210011_shopify_replay_write_lease_heartbeat.sql
sed -n '1,/^-- Replace the explicit-tenant wrappers/{ /^-- Replace the explicit-tenant wrappers/d; p; }' supabase/migrations/202611220007_shopify_replay_tenant_binding.sql > "$tmp/replay-tenant.sql"
sed -n '/^CREATE OR REPLACE FUNCTION henvalt.project_order_from_event_fenced(/,/^\$function\$;/p' supabase/migrations/202611220008_shopify_replay_object_tenant_binding.sql > "$tmp/replay-projection.sql"
test -s "$tmp/replay-tenant.sql"
test -s "$tmp/replay-projection.sql"
psql_local -f "$tmp/replay-tenant.sql"
psql_local -f supabase/migrations/202612140011_scope_shopify_replay_object_writes.sql
psql_local -f supabase/migrations/202612140012_restore_replay_graph_lineage.sql
psql_local -f "$tmp/replay-projection.sql"
psql_local -f tests/shopify-replay-connection-scope-acceptance.sql
psql_local -f supabase/migrations/202612140013_bind_canonical_replay_to_signed_receipt.sql
psql_local -f tests/shopify-replay-signed-canonical-acceptance.sql
psql_local -f supabase/migrations/202612140014_scope_legacy_ingest_writes.sql
psql_local -f tests/shopify-replay-legacy-write-scope-acceptance.sql
psql_local -f supabase/migrations/202611210008_shopify_replay_lease_fencing.sql
psql_local -f supabase/migrations/202612140015_require_replay_completion_evidence.sql
psql_local -f tests/shopify-replay-completion-evidence-acceptance.sql
bash tests/shopify-replay-completion-concurrency.sh "$tmp/socket" "$port"
if [[ "${HENVALT_TEST_N8N_DATABASE:-0}" == 1 ]]; then
  bash tests/run-n8n-database-replay.sh "$tmp/socket" "$port"
fi

psql_local -f tests/performance-agreement-bootstrap.sql
psql_local -f supabase/migrations/202611220011_billing_refund_credit_offsets.sql
psql_local -f supabase/migrations/202611220014_billing_result_lock_order_and_monotonicity.sql
psql_local -f supabase/migrations/202611220015_billing_claim_subscription_lock.sql
psql_local -f supabase/migrations/202611220016_billing_deterministic_failure_reconciliation.sql
psql_local -f supabase/migrations/202611250001_billing_egress_final_authorization.sql
psql_local -f supabase/migrations/202612140005_explicit_performance_agreement_fee_reservation.sql
psql_local -f supabase/migrations/202612140003_lock_mailersend_final_egress.sql
psql_local -f supabase/migrations/202612140007_agreement_withdrawal_egress_interlock.sql
psql_local -f supabase/migrations/202612140009_bound_refund_reservations.sql
psql_local -f tests/performance-agreement-acceptance.sql
# One connection holds the first reservation open while the second attempts
# the exact same ledger. NOWAIT rejection is retried after commit.
export HENVALT_TEST_DIR="$tmp"
cat > "$tmp/first-fee.sql" <<'SQL'
BEGIN;
SELECT henvalt.measure_billing_entry(ledger_id,NULL) FROM fixture.pending_reservation;
\! touch "$HENVALT_TEST_DIR/ready"
\! for i in $(seq 1 200); do test -f "$HENVALT_TEST_DIR/release" && exit 0; sleep 0.1; done; exit 1
COMMIT;
SQL
psql_local -qAt -f "$tmp/first-fee.sql" > "$tmp/first-fee.out" & first_pid=$!
for i in $(seq 1 200); do test -f "$tmp/ready" && break; sleep 0.1; done
test -f "$tmp/ready"
if psql_local -qAt -c "SELECT henvalt.measure_billing_entry(ledger_id,NULL) FROM fixture.pending_reservation" > "$tmp/second-fee.out" 2> "$tmp/second-fee.err"; then
  touch "$tmp/release"; wait "$first_pid"; echo "Unexpected concurrent fee authorization" >&2; exit 1
fi
grep -q 'could not obtain lock' "$tmp/second-fee.err"
touch "$tmp/release"
wait "$first_pid"
psql_local -qAt -c "SELECT henvalt.measure_billing_entry(ledger_id,NULL) FROM fixture.pending_reservation" > "$tmp/retry-fee.out"
cmp "$tmp/first-fee.out" "$tmp/retry-fee.out"
test "$(psql_local -qAt -c "SELECT count(*) FROM henvalt.billing_measurements bm JOIN fixture.pending_reservation p ON p.ledger_id=bm.ledger_entry_id WHERE bm.henvalt_fee=p.expected_fee")" = 1
test "$(psql_local -qAt -c "SELECT count(*) FROM henvalt.billing_usage_charges")" = 0
echo "PASS concurrent fee reservation rejected contention, retry returned exact existing measurement; zero charges"

psql_local -f tests/verified-order-lifecycle-bootstrap.sql
psql_local -f supabase/migrations/20261126170000_serialize_shopify_oauth_owner_claim.sql
psql_local -f supabase/migrations/202612140008_serialize_oauth_actor_workspace.sql
# Reuse the exact catalog-snapshot functions already exercised by PR #65.
sed -n '/^CREATE OR REPLACE FUNCTION henvalt.evaluate_communication_eligibility(/,/^CREATE SCHEMA fixture;/{ /^CREATE SCHEMA fixture;/d; p; }' tests/recovery-lifecycle-bootstrap.sql > "$tmp/recovery-functions.sql"
sed -n '/^CREATE OR REPLACE FUNCTION henvalt.render_email_plain_text(/,/^-- The sequence is created/{ /^-- The sequence is created/d; p; }' tests/locked-mailersend-postgres-bootstrap.sql > "$tmp/delivery-functions.sql"
test -s "$tmp/recovery-functions.sql"
test -s "$tmp/delivery-functions.sql"
# The base fixture contains a SQL-language communication stub; replace it.
psql_local -f "$tmp/recovery-functions.sql"
psql_local -f "$tmp/delivery-functions.sql"
psql_local -f supabase/migrations/202612140002_recheck_recovery_sequence_eligibility.sql
psql_local -f supabase/migrations/202612140010_merchant_recovery_controls.sql
env -i PATH="$PATH" HOME="$HOME" DENO_DIR="${DENO_DIR:-$HOME/.cache/deno}" HENVALT_FIXTURE_PORT="$port" deno run --allow-env --allow-net=127.0.0.1:"$port" tests/verified-order-lifecycle-integration.mjs

# Restore the six exact live legacy RPCs only after adapter-based boundary tests;
# then verify their catalog hashes and execution ACLs in this disposable database.
psql_local -f supabase/migrations/202612200001_restore_live_legacy_rpc_source.sql
psql_local -f tests/legacy-rpc-source-acceptance.sql
echo "PASS restored live legacy RPC source and ACL acceptance"
