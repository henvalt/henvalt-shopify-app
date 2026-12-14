#!/usr/bin/env bash
# Only the existing isolated PostgreSQL runner may invoke this bridge.
set -euo pipefail
cd "$(dirname "$0")/.."
socket="${1:?disposable socket required}"
port="${2:?disposable port required}"
[[ "$socket" == /tmp/tmp.*/socket && "$port" =~ ^[0-9]+$ && -S "$socket/.s.PGSQL.$port" && -f "${socket%/socket}/data/PG_VERSION" ]]
pg_ctl -D "${socket%/socket}/data" status >/dev/null
psql_local(){ psql -X -h "$socket" -p "$port" -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
[[ "$(psql_local -Atq -c "SELECT to_regprocedure('fixture.id(integer)') IS NOT NULL AND current_setting('data_directory') LIKE '/tmp/tmp.%/data'")" == t ]]
image=docker.n8n.io/n8nio/n8n:2.50.11@sha256:7c7e05379833719a0956c63d4c729420cb47e872614557df03521b81c0ab0fa5
dir="$(mktemp -d)"
volume="henvalt-n8n-db-fixture-${RANDOM}-$$"
cleanup(){ docker volume rm -f "$volume" >/dev/null 2>&1 || true; rm -rf "$dir"; }
trap cleanup EXIT
chmod 755 "$dir" "$socket"
mkdir "$dir/workflows"
node n8n/shopify-ingest-candidate-builder.mjs n8n/fixtures/henvalt-ingest-active-2026-11-21.sanitized.json n8n/HENVALT_INGEST_CANDIDATE_NO_SEND.json 6368d539-708f-494a-8be8-b9601d0e8607
node n8n/shopify-recovery-billing-candidate-builder.mjs
node tests/build-n8n-database-replay-fixtures.mjs "$dir/workflows" "$port"
mv "$dir/workflows/credential.json" "$dir/credential.json"
chmod -R a+rX "$dir"
# This is a synthetic local login on a loopback-only disposable database.
# No user-owned or production credentials are accessed.
psql_local -f supabase/migrations/202611210008_shopify_replay_lease_fencing.sql
psql_local -f supabase/migrations/202611210011_shopify_replay_write_lease_heartbeat.sql
sed -n '/^CREATE OR REPLACE FUNCTION henvalt.mark_webhook_processed_fenced(/,/^\$function\$;/p' supabase/migrations/202611220007_shopify_replay_tenant_binding.sql > "$dir/marker.sql"
test -s "$dir/marker.sql"
psql_local -f "$dir/marker.sql"
psql_local <<'SQL'
ALTER ROLE service_role LOGIN;
GRANT USAGE ON SCHEMA henvalt TO service_role;
REVOKE ALL ON FUNCTION henvalt.mark_webhook_processed_fenced(uuid,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION henvalt.mark_webhook_processed_fenced(uuid,text,uuid,uuid) TO service_role;
ALTER TABLE henvalt.canonical_events ALTER COLUMN currency TYPE character(3);
UPDATE henvalt.shopify_connections SET active=true WHERE id IN (fixture.id(11),fixture.id(12));
UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
UPDATE henvalt.background_jobs SET status='SUCCEEDED',completed_at=now(),locked_at=NULL,locked_by=NULL,lease_id=NULL,lease_expires_at=NULL WHERE job_type='process_shopify_webhook';
DO $$
DECLARE d text; raw jsonb; r record; sig text;
BEGIN
 FOR d IN SELECT unnest(ARRAY['a','b']) LOOP
  raw:=jsonb_build_object('id','shop-runtime-'||d,'currency','USD','event_id','wrong-body-event','idempotency_key','wrong-body-key');
  sig:=encode(extensions.hmac(convert_to(raw::text,'UTF8'),convert_to('fixture-only-signing-secret','UTF8'),'sha256'),'base64');
  SELECT * INTO r FROM henvalt.receive_shopify_webhook_v1('fixture-'||d||'.myshopify.com','shop/update','n8n-db-runtime-'||d,sig,encode(convert_to(raw::text,'UTF8'),'base64'),raw,'{}');
  IF r.http_status<>200 OR r.replay_job_id IS NULL THEN RAISE EXCEPTION 'signed n8n fixture receipt rejected'; END IF;
 END LOOP;
END $$;
SQL
docker pull "$image"
docker volume create "$volume" >/dev/null
run(){ docker run --rm --network none --cap-drop ALL --security-opt no-new-privileges \
 -e N8N_DIAGNOSTICS_ENABLED=false -e N8N_VERSION_NOTIFICATIONS_ENABLED=false -e N8N_TEMPLATES_ENABLED=false \
 -e N8N_USE_WORKFLOW_PUBLICATION_SERVICE=false \
 -e N8N_RUNNERS_ENABLED=true -e N8N_RUNNERS_MODE=internal -e N8N_LOG_LEVEL=info \
 -e EXECUTIONS_DATA_SAVE_ON_SUCCESS=all -e EXECUTIONS_DATA_SAVE_ON_ERROR=all -e EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS=true \
 -v "$volume:/home/node/.n8n" -v "$dir:/fixture:ro" -v "$socket:/pgsocket:ro" "$image" "$@"; }
run import:credentials --input=/fixture/credential.json
run import:workflow --separate --input=/fixture/workflows
# n8n 2.x only invokes published subworkflows. This is the synthetic child
# inside a fresh, network-disabled volume; no exported candidate is published.
run publish:workflow --id=runtime-db-ingest
for attempt in 1 2; do
 result="$(run execute --id=runtime-db-parent --rawOutput 2>&1)" || { printf '%s\n' "$result"; exit 1; }
 if ! printf '%s\n' "$result" | node tests/assert-n8n-runtime-result.mjs runtime-db-parent; then printf '%s\n' "$result"; exit 1; fi
 echo "PASS actual n8n recovery-to-ingest subworkflow with PostgreSQL lease and canonical RPC; completed lease replay rejected ($attempt/2)"
done
psql_local <<'SQL'
DO $$
DECLARE n integer;
BEGIN
 SELECT count(*) INTO n FROM henvalt.canonical_events ce JOIN henvalt.webhook_events w ON w.id=ce.webhook_event_id
 JOIN henvalt.background_jobs j ON j.payload->>'webhook_id'=w.id::text AND j.tenant_id=w.tenant_id
 JOIN henvalt.shopify_connections sc ON sc.id=w.shopify_connection_id AND sc.tenant_id=w.tenant_id
 WHERE w.source_event_id IN ('n8n-db-runtime-a','n8n-db-runtime-b')
 AND ce.source_event_id=w.source_event_id AND ce.tenant_id=w.tenant_id AND ce.shopify_connection_id=sc.id
 AND ce.payload=w.payload AND ce.idempotency_key=w.idempotency_key AND ce.currency='USD'
 AND w.processing_status='PROCESSED' AND j.status='SUCCEEDED' AND j.attempts=1 AND j.lease_id IS NULL;
 IF n<>2 THEN RAISE EXCEPTION 'expected two exact completed canonical replays, got %',n; END IF;
 IF (SELECT count(DISTINCT tenant_id) FROM henvalt.canonical_events WHERE source_event_id IN ('n8n-db-runtime-a','n8n-db-runtime-b'))<>2 THEN RAISE EXCEPTION 'n8n tenant isolation lost'; END IF;
 RAISE NOTICE 'PASS real n8n/PostgreSQL replay bridge: two signed receipts, two isolated tenants, exact raw evidence and lease completion, no duplicate writes';
END $$;
SQL
ALTER_ROLE_RESET="ALTER ROLE service_role NOLOGIN"
psql_local -c "$ALTER_ROLE_RESET"
