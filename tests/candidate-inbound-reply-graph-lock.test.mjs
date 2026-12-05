import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql = readFileSync(new URL("../supabase/migrations/20261205100000_inbound_reply_graph_lock.sql", import.meta.url), "utf8");

test("inbound reply takes opportunity graph lock before mutating provider/conversation state", () => {
  assert.ok(sql.includes("lock_recovery_graph_for_mutation(v_locked_tenant, v_locked_opportunity)"));
  assert.ok(sql.includes("FOR UPDATE OF cc"));
  assert.ok(sql.indexOf("lock_recovery_graph_for_mutation(v_locked_tenant, v_locked_opportunity)") <
    sql.indexOf("FOR UPDATE OF cc"));
});

test("inbound reply preserves and revalidates the exact tenant/opportunity lock identity", () => {
  assert.ok(sql.includes("v_locked_tenant uuid"));
  assert.ok(sql.includes("v_locked_opportunity uuid"));
  assert.ok(sql.includes("v_locked_tenant := v_tenant"));
  assert.ok(sql.includes("v_locked_opportunity := v_opportunity"));
  assert.ok(sql.includes("v_tenant IS DISTINCT FROM v_locked_tenant"));
  assert.ok(sql.includes("v_opportunity IS DISTINCT FROM v_locked_opportunity"));
});

test("inbound reply revalidates active conversation after acquiring graph lock", () => {
  assert.ok(sql.includes("cc.status NOT IN (''OPTED_OUT'',''CLOSED'')"));
  assert.ok(sql.includes("t.status = ''ACTIVE''"));
  assert.ok(sql.includes("lower(c.email) = v_sender"));
  assert.ok(sql.includes("IF NOT FOUND"));
  assert.ok(sql.includes("v_conversation := NULL"));
  assert.ok(sql.includes("v_recovery := NULL"));
});

test("migration is guarded against missing or unexpected deployed routine definitions", () => {
  assert.ok(sql.includes("INBOUND_REPLY_GRAPH_LOCK_ROUTINE_MISSING"));
  assert.ok(sql.includes("INBOUND_REPLY_GRAPH_LOCK_DECLARATION_ANCHOR_MISMATCH"));
  assert.ok(sql.includes("INBOUND_REPLY_GRAPH_LOCK_BODY_ANCHOR_MISMATCH"));
  assert.ok(sql.includes("INBOUND_REPLY_GRAPH_LOCK_ALREADY_PRESENT"));
});
