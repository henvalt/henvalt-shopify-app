#!/usr/bin/env bash
set -euo pipefail

psql -v ON_ERROR_STOP=1 <<'SQL'
CREATE SCHEMA IF NOT EXISTS henvalt;
CREATE OR REPLACE FUNCTION henvalt.lock_recovery_graph_for_mutation(p_tenant_id uuid,p_opportunity_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog','pg_temp' AS $function$
BEGIN
  IF p_tenant_id IS NULL OR p_opportunity_id IS NULL THEN
    RAISE EXCEPTION 'RECOVERY_GRAPH_LOCK_IDENTITY_REQUIRED' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'henvalt:recovery-graph:'||p_tenant_id::text||':'||p_opportunity_id::text,0
  ));
END;
$function$;

CREATE OR REPLACE FUNCTION public.measure_graph_lock_wait(p_tenant uuid,p_opportunity uuid)
RETURNS numeric LANGUAGE plpgsql AS $function$
DECLARE started_at timestamptz := clock_timestamp();
BEGIN
  PERFORM henvalt.lock_recovery_graph_for_mutation(p_tenant,p_opportunity);
  RETURN extract(epoch FROM clock_timestamp()-started_at);
END;
$function$;
SQL

tenant='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
same='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
other='cccccccc-cccc-4ccc-8ccc-cccccccccccc'

# Hold one graph lock in a separate transaction.
psql -v ON_ERROR_STOP=1 >/tmp/henvalt-lock-holder.log 2>&1 <<SQL &
BEGIN;
SELECT henvalt.lock_recovery_graph_for_mutation('$tenant','$same');
SELECT pg_sleep(1.4);
COMMIT;
SQL
holder_pid=$!
sleep 0.2

same_wait=$(psql -v ON_ERROR_STOP=1 -Atc "SELECT public.measure_graph_lock_wait('$tenant','$same')")
other_wait=$(psql -v ON_ERROR_STOP=1 -Atc "SELECT public.measure_graph_lock_wait('$tenant','$other')")
wait "$holder_pid"

awk -v n="$same_wait" 'BEGIN { if (n < 0.7) { print "same graph lock did not serialize: " n; exit 1 } }'
awk -v n="$other_wait" 'BEGIN { if (n > 0.5) { print "different graph lock unexpectedly serialized: " n; exit 1 } }'

psql -v ON_ERROR_STOP=1 <<SQL
BEGIN;
SELECT henvalt.lock_recovery_graph_for_mutation('$tenant','$same');
SELECT henvalt.lock_recovery_graph_for_mutation('$tenant','$same');
COMMIT;
SQL

echo "PASS: per-opportunity transaction locks serialize same graph, permit independent graphs, and are reentrant"
