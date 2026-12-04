import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql=readFileSync(new URL("../supabase/migrations/20261204190000_recovery_graph_lock_coordination.sql",import.meta.url),"utf8");

test("recovery graph lock is transaction-scoped and identity-bound",()=>{
  assert.ok(sql.includes("pg_advisory_xact_lock"));
  assert.ok(sql.includes("IF p_tenant_id IS NULL THEN"));
  assert.ok(sql.includes("COALESCE(p_opportunity_id::text,'unscoped')"));
  assert.ok(sql.includes("'henvalt:recovery-graph:'"));
});

test("core recovery lifecycle writers acquire graph lock before row-lock anchors",()=>{
  for(const marker of [
    "GRAPH_LOCK_CREATE_INTERVENTION_ANCHOR_MISMATCH",
    "GRAPH_LOCK_CREATE_DELIVERY_ANCHOR_MISMATCH",
    "GRAPH_LOCK_AUTHORIZATION_ANCHOR_MISMATCH",
    "GRAPH_LOCK_RESULT_PARENT_ANCHOR_MISMATCH",
    "GRAPH_LOCK_SUPPRESSION_ENTRY_ANCHOR_MISMATCH",
    "GRAPH_LOCK_ORDER_STOP_ANCHOR_MISMATCH",
    "GRAPH_LOCK_CLAIM_ANCHOR_MISMATCH",
    "GRAPH_LOCK_FAILURE_RESOLUTION_ANCHOR_MISMATCH",
    "GRAPH_LOCK_CONSENT_ENTRY_ANCHOR_MISMATCH",
    "GRAPH_LOCK_SENDER_PROFILE_LOOP_ANCHOR_MISMATCH",
    "GRAPH_LOCK_PROVIDER_TOKEN_ANCHOR_MISMATCH",
    "GRAPH_LOCK_SCHEDULE_NEXT_ANCHOR_MISMATCH",
    "GRAPH_LOCK_LEDGER_ANCHOR_MISMATCH",
    "GRAPH_LOCK_STALE_RECOVERY_ENTRY_ANCHOR_MISMATCH",
    "GRAPH_LOCK_ELIGIBILITY_ANCHOR_MISMATCH",
    "GRAPH_LOCK_CREATE_SEQUENCE_ANCHOR_MISMATCH",
    "GRAPH_LOCK_ONE_OFF_PREPARE_ANCHOR_MISMATCH",
    "GRAPH_LOCK_ONE_OFF_REAUTHORIZE_ANCHOR_MISMATCH"
  ]) assert.ok(sql.includes(marker),marker);
});

test("multi-opportunity revocation locks in deterministic order",()=>{
  assert.ok(sql.includes("ORDER BY o.id"));
  assert.ok(sql.includes("PERFORM henvalt.lock_recovery_graph_for_mutation(p_tenant_id,v_opportunity_id)"));
});

test("migration explicitly states incomplete writer coverage",()=>{
  assert.ok(sql.includes("This does not protect direct SQL writers or unpatched RPCs"));
});
