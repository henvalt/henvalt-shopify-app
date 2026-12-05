import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const candidate = JSON.parse(readFileSync(
  new URL("../n8n/candidates/HENVALT_DELIVERY_edge_only_staging_candidate_2026-12-05.json", import.meta.url),
  "utf8",
));
const workflow = candidate.workflow;
const byName = new Map(workflow.nodes.map(node => [node.name, node]));

test("candidate is inactive, staging-only, and has no embedded credentials", () => {
  assert.equal(workflow.active, false);
  assert.equal(workflow.id, "00000000-0000-4000-8000-999999999998");
  assert.equal(workflow.name, "HENVALT_DELIVERY_CANDIDATE_EDGE_ONLY_STAGING");
  const serialized = JSON.stringify(candidate);
  assert.doesNotMatch(serialized, /ocyplckdojdubyrsxcxa/);
  assert.doesNotMatch(serialized, /api\.mailersend\.com\/v1\/email/);
  assert.match(serialized, /xidhtmrfvsgfmyltjuja\.supabase\.co/);
  for (const node of workflow.nodes) {
    assert.equal(Boolean(node.credentials), false, node.name);
    assert.equal(Boolean(node.parameters?.nodeCredentialType), false, node.name);
    assert.notEqual(node.parameters?.authentication, "predefinedCredentialType", node.name);
  }
});

test("Edge Function is the only normal delivery and provider-egress owner", () => {
  assert.ok(byName.has("HENVALT Delivery Edge Function"));
  assert.ok(!byName.has("Authorize & Context"));
  assert.ok(!byName.has("Build Reply-To Address"));
  assert.ok(!byName.has("MailerSend One-Off Test Email"));
  assert.ok(!byName.has("One-Off Test Email Trigger"));
  const edge = byName.get("HENVALT Delivery Edge Function");
  assert.match(edge.parameters.url, /xidhtmrfvsgfmyltjuja\.supabase\.co\/functions\/v1\/henvalt-mailersend-delivery/);
  assert.match(edge.parameters.jsonBody, /tenant_id/);
  assert.match(edge.parameters.jsonBody, /delivery_request_id/);
  for (const field of ["from_email", "from_name", "reply_to", "to:", "subject", "html_body", "text_body"]) {
    assert.doesNotMatch(edge.parameters.jsonBody, new RegExp(field));
  }
});

test("every webhook path is isolated from the prior workflow", () => {
  const paths = workflow.nodes.filter(n => n.type === "n8n-nodes-base.webhook").map(n => n.parameters.path);
  assert.ok(paths.length > 0);
  for (const path of paths) assert.match(path, /-staging-candidate$/);
});

test("classifier records pre-provider failures separately from provider outcomes", () => {
  const code = byName.get("Classify Result").parameters.jsCode;
  assert.match(code, /henvalt_delivery_stage/);
  assert.match(code, /pre_provider/);
  assert.match(code, /provider_egress/);
  assert.match(code, /should_record_result/);
  assert.match(code, /EDGE_TRANSPORT_AMBIGUOUS/);
});

test("retry lease context is preserved without accepting caller message fields", () => {
  const validate = byName.get("Validate & Normalize").parameters.jsCode;
  const edgeBody = byName.get("HENVALT Delivery Edge Function").parameters.jsonBody;
  const classify = byName.get("Classify Result").parameters.jsCode;
  const response = byName.get("Build Delivery Response").parameters.jsCode;
  for (const field of ["retry_job_id","retry_worker_id","generation_number","retry_generation_number"]) {
    assert.match(validate, new RegExp(field));
  }
  for (const field of ["retry_job_id","retry_worker_id","generation_number"]) {
    assert.match(edgeBody, new RegExp(field));
  }
  assert.match(classify, /retry_job_claim_lost/);
  assert.match(classify, /should_record_result = false/);
  assert.match(response, /retry_job_claim_lost/);
});
