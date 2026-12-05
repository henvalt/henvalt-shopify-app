\set ON_ERROR_STOP on
\i tests/inbound-reply-graph-lock-bootstrap.sql
\i supabase/migrations/20261205100000_inbound_reply_graph_lock.sql
DO $assert$
DECLARE d text;
BEGIN
  d := pg_get_functiondef('henvalt.process_mailersend_inbound_reply(jsonb,text)'::regprocedure);
  IF position('lock_recovery_graph_for_mutation(v_locked_tenant, v_locked_opportunity)' IN d) = 0 THEN
    RAISE EXCEPTION 'inbound reply graph lock call missing';
  END IF;
  IF position('v_locked_tenant uuid' IN d) = 0
     OR position('v_locked_opportunity uuid' IN d) = 0 THEN
    RAISE EXCEPTION 'captured graph lock identity declarations missing';
  END IF;
  IF position('v_tenant IS DISTINCT FROM v_locked_tenant' IN d) = 0
     OR position('v_opportunity IS DISTINCT FROM v_locked_opportunity' IN d) = 0 THEN
    RAISE EXCEPTION 'graph lock identity revalidation missing';
  END IF;
  IF position('FOR UPDATE OF cc' IN d) = 0 THEN
    RAISE EXCEPTION 'conversation revalidation row lock missing';
  END IF;
  IF position('v_conversation := NULL' IN d) = 0 THEN
    RAISE EXCEPTION 'stale conversation fail-closed branch missing';
  END IF;
END
$assert$;
\echo 'PASS: inbound reply migration patch and lock identity revalidation applied to synthetic PostgreSQL routine fixture'
