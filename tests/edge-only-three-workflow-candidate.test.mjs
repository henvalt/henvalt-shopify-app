import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const delivery = JSON.parse(readFileSync("n8n/HENVALT_DELIVERY_CANDIDATE_EDGE_ONLY_STAGING.json", "utf8"));
const recovery = JSON.parse(readFileSync("n8n/HENVALT_RECOVERY_CANDIDATE_EDGE_ONLY_STAGING.json", "utf8"));
const byName = workflow => new Map(workflow.nodes.map(node => [node.name,node]));

test("the Edge-only staging pair is inactive and preserves the three-workflow IDs", () => {
  assert.equal(delivery.id,"00000000-0000-4000-8000-999999999998");
  assert.equal(delivery.name,"HENVALT_DELIVERY_CANDIDATE_EDGE_ONLY_STAGING");
  assert.equal(recovery.id,"00000000-0000-4000-8000-999999999994");
  assert.equal(recovery.name,"HENVALT_RECOVERY_CANDIDATE_EDGE_ONLY_STAGING");
  for (const workflow of [delivery,recovery]) {
    assert.equal(workflow.active,false);
    assert.equal(workflow.settings.availableInMCP,false);
    for (const node of workflow.nodes) {
      assert.equal(Boolean(node.credentials),false,node.name);
      assert.equal(Boolean(node.webhookId),false,node.name);
    }
  }
});

test("recovery retry generations target the Edge-only delivery workflow", () => {
  const nodes=byName(recovery);
  assert.equal(nodes.get("Call HENVALT_DELIVERY").parameters.workflowId.value,delivery.id);
  assert.equal(nodes.get("Call HENVALT_INGEST Replay Entry").parameters.workflowId.value,"00000000-0000-4000-8000-999999999999");
  assert.ok(nodes.has("Retry Job Claim Lost?"));
  assert.equal(recovery.connections["Retry Job Claim Lost?"].main[0][0].node,"Stop Delivery Retry Job Claim Lost");
});

test("delivery uses one Edge Function authority and carries retry lease identity", () => {
  const nodes=byName(delivery);
  assert.ok(nodes.has("HENVALT Delivery Edge Function"));
  assert.ok(!nodes.has("Authorize & Context"));
  assert.ok(!nodes.has("Build Reply-To Address"));
  assert.ok(!nodes.has("MailerSend One-Off Test Email"));
  const edge=nodes.get("HENVALT Delivery Edge Function");
  assert.match(edge.parameters.url,/xidhtmrfvsgfmyltjuja\.supabase\.co\/functions\/v1\/henvalt-mailersend-delivery/);
  for (const field of ["tenant_id","delivery_request_id","retry_job_id","retry_worker_id","generation_number"]) {
    assert.match(edge.parameters.jsonBody,new RegExp(field));
  }
  const classifier=nodes.get("Classify Result").parameters.jsCode;
  assert.match(classifier,/retry_job_claim_lost/);
  assert.match(classifier,/should_record_result = false/);
  assert.match(classifier,/delivery_claim_lost/);
  const record=nodes.get("Record Delivery Result");
  assert.match(record.parameters.url,/record_mailersend_delivery_result_v2/);
  assert.match(record.parameters.jsonBody,/p_attempt_id/);
  const response=nodes.get("Build Delivery Response").parameters.jsCode;
  assert.match(response,/delivery_attempt_id/);
  assert.match(response,/pre_provider_failure/);
});

test("candidate pair contains no production endpoints or direct provider send path", () => {
  const serialized=JSON.stringify([delivery,recovery]);
  assert.doesNotMatch(serialized,/ocyplckdojdubyrsxcxa/);
  assert.doesNotMatch(serialized,/api\.mailersend\.com\/v1\/email/);
  assert.doesNotMatch(serialized,/henvalt-reply-ai\.chmuhammadrehan18\.workers\.dev/);
  assert.match(serialized,/supabase-staging\.invalid/);
});

test("delivery candidate graph has no dangling node or connection references", () => {
  const names = new Set(delivery.nodes.map(node => node.name));
  for (const [source, outputs] of Object.entries(delivery.connections)) {
    assert.ok(names.has(source), "missing connection source: " + source);
    for (const output of outputs.main || []) {
      for (const target of output || []) assert.ok(names.has(target.node), "missing connection target: " + target.node);
    }
  }
});
