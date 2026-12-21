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
  create_intervention: ["henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid)", "8a4ec3793c082d36b3f5408d2150d395"],
  enqueue_execute_intervention: ["henvalt.enqueue_execute_intervention(uuid)", "dc42bacd67e5cfdc2c0593401c0cdccc"],
  create_intervention_and_enqueue: ["henvalt.create_intervention_and_enqueue(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid)", "9a8d591eb9508ac7dd22142c8b5fc4a6"],
  create_recovery_sequence: ["henvalt.create_recovery_sequence(uuid)", "fa5c5f5fc70f2a524cc18ffc5fa41031"],
  evaluate_communication_eligibility: ["henvalt.evaluate_communication_eligibility(uuid,uuid,text,text,jsonb)", "5ffd29f175fca779d2900c5587aa6030"],
  evaluate_opportunity_communication_eligibility: ["henvalt.evaluate_opportunity_communication_eligibility(uuid,uuid)", "2e1b3f1bdd4305805b2451f834ff35ed"],
  evaluate_eligibility: ["henvalt.evaluate_eligibility(uuid)", "a69911887215d81729c93564f76574bd"],
  reconcile_deferred_payment_webhooks: ["henvalt.reconcile_deferred_payment_webhooks(integer)", "daa3924c89cfcf1035ce6744af57ef73"],
};

test("restored legacy RPC source contains the complete exact live catalog dependency chain", () => {
  for (const [name, [signature, digest]] of Object.entries(expected)) {
    const declaration = "CREATE OR REPLACE FUNCTION " + signature.split("(")[0] + "(";
    assert.ok(sql.includes(declaration), name + " definition missing");
    const start = sql.indexOf(declaration);
    const next = sql.indexOf("CREATE OR REPLACE FUNCTION ", start + 1);
    const revoke = sql.indexOf("REVOKE ALL ON FUNCTION", start);
    const end = Math.min(...[next, revoke].filter((value) => value >= 0));
    const block = sql.slice(start, end).trim();
    assert.match(block, /SECURITY DEFINER/i, name + " must preserve SECURITY DEFINER");
    assert.match(block, /SET search_path/i, name + " must preserve pinned search_path");
    assert.match(block, /\\$function\\$\\s*;$/, name + " SQL statement must be terminated");
    // pg_get_functiondef() returns the canonical function definition without
    // the SQL statement terminator. Keep that terminator in the migration,
    // but exclude it from the catalog-definition hash.
    const catalogDefinition = block.replace(/;\\s*$/, "");
    assert.equal(createHash("md5").update(catalogDefinition).digest("hex"), digest, name + " differs from verified production/staging definition");
  }
});

test("restored RPCs retain the restricted service-role-only execute grants", () => {
  assert.match(sql, /REVOKE ALL ON FUNCTION[\s\S]*FROM PUBLIC, anon, authenticated;/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION[\s\S]*TO service_role;/);
  assert.doesNotMatch(sql, /GRANT EXECUTE ON FUNCTION[\s\S]*TO PUBLIC\b/i);
});
