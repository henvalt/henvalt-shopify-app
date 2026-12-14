#!/usr/bin/env bash
# Existing disposable PostgreSQL runner only. Test actual competing sessions.
set -euo pipefail
socket="${1:?disposable socket required}"
port="${2:?disposable port required}"
[[ "$socket" == /tmp/tmp.*/socket && "$port" =~ ^[0-9]+$ && -S "$socket/.s.PGSQL.$port" && -f "${socket%/socket}/data/PG_VERSION" ]]
psqlx(){ psql -X -h "$socket" -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
[[ "$(psqlx -c "SELECT to_regprocedure('fixture.id(integer)') IS NOT NULL AND current_setting('data_directory') LIKE '/tmp/tmp.%/data'")" == t ]]
dir="$(mktemp -d)"
owner=""
cleanup(){
 if [[ -n "$owner" ]]; then kill "$owner" 2>/dev/null || true; wait "$owner" 2>/dev/null || true; fi
 rm -rf "$dir"
}
trap cleanup EXIT
export HENVALT_REPLAY_TEST_DIR="$dir"
psqlx > "$dir/ids" <<'SQL'
WITH raw AS (SELECT '{"id":"concurrency-shop-update"}'::jsonb AS payload)
SELECT r.webhook_id AS wh, r.replay_job_id AS job, r.tenant_id AS tenant, r.correlation_id AS corr
FROM raw CROSS JOIN LATERAL henvalt.receive_shopify_webhook_v1(
 'fixture-b.myshopify.com','shop/update','completion-concurrency-receipt',
 encode(extensions.hmac(convert_to(raw.payload::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64'),
 encode(convert_to(raw.payload::text,'UTF8'),'base64'),raw.payload,'{}') r
WHERE r.http_status=200 AND r.replay_job_id IS NOT NULL \gset
UPDATE henvalt.background_jobs SET status='CLAIMED',locked_by='completion-concurrency-owner',locked_at=clock_timestamp(),
 lease_id=gen_random_uuid(),lease_expires_at=clock_timestamp()+interval '3 minutes'
WHERE id=:'job'::uuid RETURNING lease_id AS lease \gset
SELECT e.event_id AS canonical FROM henvalt.upsert_canonical_event_fenced(
 :'job'::uuid,'completion-concurrency-owner',:'lease'::uuid,:'tenant'::uuid,:'wh'::uuid,
 'shop/update','OTHER','shopify','completion-concurrency-receipt',NULL,NULL,NULL,NULL,
 clock_timestamp(),0,NULL,'{"id":"concurrency-shop-update"}','{}',
 'shopify:fixture-b.myshopify.com:completion-concurrency-receipt',:'corr'::uuid) e \gset
SELECT henvalt.mark_webhook_processed_fenced(:'job'::uuid,'completion-concurrency-owner',:'lease'::uuid,:'wh'::uuid) AS marked \gset
\if :marked
SELECT concat_ws('|',:'job',:'lease',:'wh',:'canonical');
\else
\quit 3
\endif
SQL
IFS='|' read -r job lease receipt canonical < "$dir/ids"
for value in "$job" "$lease" "$receipt" "$canonical"; do [[ "$value" =~ ^[0-9a-f-]{36}$ ]]; done
complete="SELECT henvalt.complete_shopify_replay_job('$job','completion-concurrency-owner','$lease')"
ready(){
 for i in $(seq 1 200); do [[ -f "$dir/ready" ]] && return 0; sleep 0.1; done
 cat "$dir/owner.log" >&2; return 1
}
contender(){
 local label="$1" start end result
 start="$(date +%s%3N)"
 result="$(psqlx -c "SET statement_timeout='1500ms'; $complete")"
 end="$(date +%s%3N)"
 [[ "$result" == f ]]
 [[ $((end-start)) -lt 1500 ]]
 printf 'PASS replay completion %s contention: %sms, no wait/false completion\n' "$label" "$((end-start))"
}
# Model the ingress lock order: receipt is locked by another transaction.
# Completion must not block on the inverse lock order or clear the lease.
cat > "$dir/hold.sql" <<SQL
BEGIN;
SELECT id FROM henvalt.webhook_events WHERE id='$receipt' FOR UPDATE;
\! touch "\$HENVALT_REPLAY_TEST_DIR/ready"
\! for i in \$(seq 1 200); do test -f "\$HENVALT_REPLAY_TEST_DIR/release" && exit 0; sleep 0.1; done; exit 1
COMMIT;
SQL
psqlx -f "$dir/hold.sql" > "$dir/owner.log" 2>&1 & owner=$!
ready
contender receipt-lock
[[ "$(psqlx -c "SELECT status='CLAIMED' AND lease_id='$lease' FROM henvalt.background_jobs WHERE id='$job'")" == t ]]
touch "$dir/release"
wait "$owner"; owner=""
rm -f "$dir/ready" "$dir/release"
# Two callers holding the identical valid lease compete. The first's successful
# completion is still uncommitted while the second attempts completion.
cat > "$dir/hold.sql" <<SQL
BEGIN;
$complete;
\! touch "\$HENVALT_REPLAY_TEST_DIR/ready"
\! for i in \$(seq 1 200); do test -f "\$HENVALT_REPLAY_TEST_DIR/release" && exit 0; sleep 0.1; done; exit 1
COMMIT;
SQL
psqlx -f "$dir/hold.sql" > "$dir/owner.log" 2>&1 & owner=$!
ready
contender competing-job-lock
touch "$dir/release"
wait "$owner"; owner=""
[[ "$(cat "$dir/owner.log")" == t ]]
[[ "$(psqlx -c "SELECT status='SUCCEEDED' AND lease_id IS NULL AND lease_expires_at IS NULL AND locked_by IS NULL AND completed_at IS NOT NULL FROM henvalt.background_jobs WHERE id='$job'")" == t ]]
[[ "$(psqlx -c "$complete")" == f ]]
psqlx -c "DELETE FROM henvalt.background_jobs WHERE id='$job'; DELETE FROM henvalt.canonical_events WHERE id='$canonical'; DELETE FROM henvalt.webhook_events WHERE id='$receipt';"
echo "PASS actual replay completion concurrency: exactly one successful completion; terminal lease fenced"
