\set ON_ERROR_STOP on
\i tests/candidate-recovery-graph-lock-coordination-bootstrap.sql
\i supabase/migrations/20261204190000_recovery_graph_lock_coordination.sql

DO $assert$
DECLARE d text;
BEGIN
 d:=pg_get_functiondef('henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamptz,text,text,text,uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'create_intervention patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.create_delivery_request(uuid,uuid,text,henvalt.delivery_mode,text,text,text,timestamptz,text,uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'create_delivery_request patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'authorize patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.record_delivery_result(uuid,text,text,integer,henvalt.delivery_state,text,boolean,jsonb)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'record result patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.suppress_customer_recovery(uuid,uuid,text)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'suppression patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.stop_recovery_after_order(uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'order stop patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.claim_intervention_for_send(uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'claim patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'failure resolution patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.get_mailersend_token_for_delivery(uuid,uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'token patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.schedule_next_recovery_intervention(uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'schedule patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.post_recovery_to_ledger(uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'ledger patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.recover_stale_interventions(integer)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'stale recovery patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'consent patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.control_plane_update_sender_profile(text,jsonb)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'sender profile patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'eligibility patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.create_recovery_sequence(uuid)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'sequence patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.prepare_one_off_test_delivery(uuid,text)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'one-off prepare patch missing'; END IF;
 d:=pg_get_functiondef('henvalt.reauthorize_one_off_test_delivery(uuid,text)'::regprocedure);
 IF position('lock_recovery_graph_for_mutation' in d)=0 THEN RAISE EXCEPTION 'one-off reauthorize patch missing'; END IF;
END
$assert$;

\echo 'PASS: graph lock migration source patches applied to synthetic PostgreSQL 17 routine fixtures'
