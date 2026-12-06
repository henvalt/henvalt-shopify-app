#!/usr/bin/env bash
set -euo pipefail
: "\${DATABASE_URL:?DATABASE_URL is required}"
export PGAPPNAME="henvalt-result-reaper-race"

# Session A owns the parent intervention lock, then records a definitive
# pre-egress failure before committing. The deliberate pause gives Session B
# time to enter the real reaper while the parent lock is held.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 > /tmp/henvalt-race-session-a.log 2>&1 <<'SQL' &
BEGIN;
SET LOCAL application_name = 'henvalt-race-session-a';
SELECT 1
  FROM henvalt.recovery_interventions
 WHERE id='99999999-9999-4999-8999-999999999999'
 FOR UPDATE;
SELECT pg_sleep(3);
SELECT henvalt.record_mailersend_delivery_result_v2(
  '11111111-1111-4111-8111-111111111111',
  '80808080-8080-4080-8080-808080808080',
  (SELECT current_attempt_id FROM henvalt.delivery_requests WHERE id='80808080-8080-4080-8080-808080808080'),
  'mailersend', NULL, 503, 'FAILED'::henvalt.delivery_state,
  'SYNTHETIC_PRE_EGRESS_FAILURE', true,
  '{"henvalt_delivery_stage":"pre_provider","race":"result_wins"}'::jsonb
);
COMMIT;
SQL
session_a_pid=$!

# Do not rely on a blind sleep: wait until PostgreSQL confirms Session A is
# inside its lock-holding transaction before invoking the reaper from Session B.
ready=0
for _ in $(seq 1 100); do
  if psql "$DATABASE_URL" -XAt -v ON_ERROR_STOP=1 -c \
    "SELECT count(*) FROM pg_stat_activity WHERE application_name='henvalt-race-session-a' AND state='active' AND query LIKE '%pg_sleep%';" \
    | grep -qx '1'; then
    ready=1
    break
  fi
  sleep 0.1
done
if [[ "$ready" != "1" ]]; then
  cat /tmp/henvalt-race-session-a.log
  kill "$session_a_pid" 2>/dev/null || true
  echo "race setup failed: Session A never acquired its parent lock" >&2
  exit 1
fi

# Session B executes the production reaper while Session A holds the parent
# lock. SKIP LOCKED must make it skip this candidate, not block or mutate it.
reaped_during_lock=$(psql "$DATABASE_URL" -XAt -v ON_ERROR_STOP=1 -c \
  "SET application_name='henvalt-race-session-b'; SELECT henvalt.reap_stale_mailersend_delivery_claims(10);")
reaped_during_lock=$(printf '%s\n' "$reaped_during_lock" | tail -n 1)
if [[ "$reaped_during_lock" != "0" ]]; then
  echo "reaper should skip the locked parent; got $reaped_during_lock" >&2
  wait "$session_a_pid" || true
  exit 1
fi

wait "$session_a_pid"

# After Session A commits its definitive result, the expired-claim reaper must
# still find nothing eligible. This proves the result/reaper serialization
# outcome and checks the durable request/attempt state.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
DO $assert$
DECLARE
  v_request henvalt.delivery_requests%ROWTYPE;
  v_attempt henvalt.delivery_attempts%ROWTYPE;
BEGIN
  SELECT * INTO v_request
    FROM henvalt.delivery_requests
   WHERE id='80808080-8080-4080-8080-808080808080';
  SELECT * INTO v_attempt
    FROM henvalt.delivery_attempts
   WHERE id=v_request.current_attempt_id;

  IF v_request.status <> 'FAILED'
     OR v_request.provider_claim_token_hash IS NOT NULL
     OR v_request.provider_claim_expires_at IS NOT NULL
     OR v_attempt.state <> 'FAILED'
     OR v_attempt.error_class <> 'SYNTHETIC_PRE_EGRESS_FAILURE' THEN
    RAISE EXCEPTION 'Result-wins race ended in an inconsistent request/attempt state';
  END IF;

  IF henvalt.reap_stale_mailersend_delivery_claims(10) <> 0 THEN
    RAISE EXCEPTION 'Reaper incorrectly reclaimed a request after result commit';
  END IF;
END
$assert$;
SELECT 'two-session result-versus-expired-claim-reaper race passed' AS result;
SQL
