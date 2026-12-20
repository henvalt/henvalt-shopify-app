import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";

const sql = readFileSync(new URL("../supabase/migrations/202612200001_restore_live_legacy_rpc_source.sql", import.meta.url), "utf8");
const expected = {
  upsert_customer: ["henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)", "e7534f1c3bc38e6186ac4f06552441ae"],
  upsert_checkout: ["henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)", "1807116bafb10c0565a3deaa623ba9a3"],
  create_opportunity_idempotent: ["henvalt.create_opportunity_idempotent(uuid,uuid,uuid,uuid,henvalt.opportunity_type,numeric,character,numeric,text,timestamp with time zone,uuid)", "3e12b1704081522d7661b2a5dbacb2da"],
  get_recovery_flow_delay: ["henvalt.get_recovery_flow_delay(uuid,text)", "cd5b455d51c58def518c965bfba09e5f"],
  defer_payment_webhook_reconciliation: ["henvalt.defer_payment_webhook_reconciliation(uuid,text)", "ed7098471d438edeaf163d887be29d43"],
  reconcile_deferred_payment_webhooks: ["henvalt.reconcile_deferred_payment_webhooks(integer)", "daa3924c89cfcf1035ce6744af57ef73"],
};

test("restored legacy RPC source contains the six exact live catalog definitions", () => {
  for (const [name, [signature, digest]] of Object.entries(expected)) {
    assert.ok(sql.includes("CREATE OR REPLACE FUNCTION " + signature.split("(")[0] + "("), name + " definition missing");
    const start = sql.indexOf("CREATE OR REPLACE FUNCTION " + signature.split("(")[0] + "(");
    const next = sql.indexOf("CREATE OR REPLACE FUNCTION ", start + 1);
    const block = sql.slice(start, next < 0 ? sql.indexOf("REVOKE ALL ON FUNCTION", start) : next).trim();
    assert.match(block, /SECURITY DEFINER/i, name + " must preserve SECURITY DEFINER");
    assert.match(block, /SET search_path/i, name + " must preserve pinned search_path");
    const normalized = block.replace(/;\s*$/, "");
    assert.equal(createHash("md5").update(normalized).digest("hex"), digest, name + " differs from verified production/staging definition");
  }
});

test("restored RPCs retain the restricted service-role-only execute grants", () => {
  assert.match(sql, /REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC, anon, authenticated;/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION[\s\S]*TO service_role;/);
  assert.doesNotMatch(sql, /GRANT EXECUTE ON FUNCTION[\s\S]*TO PUBLIC\b/i);
});
