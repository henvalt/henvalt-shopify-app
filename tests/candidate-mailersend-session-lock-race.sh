#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL is required}"
KEY="henvalt:customer-communication:11111111-1111-4111-8111-111111111111:customer@example.invalid"

psql "$DATABASE_URL" -v ON_ERROR_STOP=1 <<'SQL'
DROP TABLE IF EXISTS egress_lock_order;
DROP TABLE IF EXISTS egress_lock_suppression;
CREATE TABLE egress_lock_order (
  phase text NOT NULL,
  happened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE egress_lock_suppression (
  recipient_key text PRIMARY KEY
);
SQL

# Same backend must be able to take the transaction-level lock used by the
# SECURITY DEFINER authorization RPC while it already owns the session lock.
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "
  BEGIN;
  SELECT pg_advisory_lock(hashtextextended('$KEY', 0));
  SELECT pg_advisory_xact_lock(hashtextextended('$KEY', 0));
  COMMIT;
  SELECT pg_advisory_unlock(hashtextextended('$KEY', 0));
" >/dev/null

# Egress-first: the revocation writer must not commit until the bounded provider
# handoff has completed and the session-level lock has been released.
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "
  SELECT pg_advisory_lock(hashtextextended('$KEY', 0));
  SELECT pg_sleep(2);
  INSERT INTO egress_lock_order(phase) VALUES ('provider_handoff_completed');
  SELECT pg_advisory_unlock(hashtextextended('$KEY', 0));
" >/tmp/egress-lock-holder.log 2>&1 &
holder_pid=$!
sleep 0.25
started_ns=$(date +%s%N)
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "
  BEGIN;
  SELECT pg_advisory_xact_lock(hashtextextended('$KEY', 0));
  INSERT INTO egress_lock_suppression(recipient_key) VALUES ('$KEY');
  INSERT INTO egress_lock_order(phase) VALUES ('revocation_committed');
  COMMIT;
" >/dev/null
elapsed_ms=$(( ($(date +%s%N) - started_ns) / 1000000 ))
wait "$holder_pid"
if (( elapsed_ms < 1200 )); then
  echo "FAIL: revocation did not wait for the provider handoff (elapsed ${elapsed_ms}ms)"
  exit 1
fi
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "
  DO \$\$
  DECLARE a timestamptz; b timestamptz;
  BEGIN
    SELECT happened_at INTO a FROM egress_lock_order WHERE phase='provider_handoff_completed';
    SELECT happened_at INTO b FROM egress_lock_order WHERE phase='revocation_committed';
    IF a IS NULL OR b IS NULL OR a >= b THEN
      RAISE EXCEPTION 'EGRESS_FIRST_ORDERING_FAILED';
    END IF;
  END;
  \$\$;
" >/dev/null

# Revocation-first: a worker acquiring the session lock afterward must observe
# the committed suppression before it can cross the provider boundary.
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "TRUNCATE egress_lock_order, egress_lock_suppression;" >/dev/null
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "
  BEGIN;
  SELECT pg_advisory_xact_lock(hashtextextended('$KEY', 0));
  INSERT INTO egress_lock_suppression(recipient_key) VALUES ('$KEY');
  SELECT pg_sleep(2);
  COMMIT;
" >/tmp/egress-lock-revocation.log 2>&1 &
revocation_pid=$!
sleep 0.25
started_ns=$(date +%s%N)
observed=$(psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -Atc "
  SELECT pg_advisory_lock(hashtextextended('$KEY', 0));
  SELECT CASE WHEN EXISTS(SELECT 1 FROM egress_lock_suppression WHERE recipient_key='$KEY') THEN 'SUPPRESSED' ELSE 'CLEAR' END;
  SELECT pg_advisory_unlock(hashtextextended('$KEY', 0));
")
elapsed_ms=$(( ($(date +%s%N) - started_ns) / 1000000 ))
wait "$revocation_pid"
if [[ "$observed" != *SUPPRESSED* ]] || (( elapsed_ms < 1200 )); then
  echo "FAIL: worker did not wait for and observe the committed suppression (elapsed ${elapsed_ms}ms, result=$observed)"
  exit 1
fi

echo "PASS: session-level egress lock serializes both orders with transaction-level communication writers"
