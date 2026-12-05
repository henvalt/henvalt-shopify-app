import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(
  new URL("../supabase/functions/henvalt-mailersend-delivery/handler.mjs", import.meta.url),
  "utf8",
);

test("delivery accepts only tenant and request identifiers from caller", () => {
  assert.match(source, /tenantId\s*=\s*body\?\.tenant_id/);
  assert.match(source, /deliveryRequestId\s*=\s*body\?\.delivery_request_id/);
  assert.doesNotMatch(source, /const recipient\s*=\s*body\./);
  assert.doesNotMatch(source, /const sender\s*=\s*body\./);
  assert.doesNotMatch(source, /const subject\s*=\s*body\./);
  assert.doesNotMatch(source, /const html\s*=\s*body\./);
  assert.doesNotMatch(source, /const textBody\s*=\s*body\./);
});

test("delivery calls authoritative authorization before credential release", () => {
  const authorize = source.indexOf("/rpc/authorize_delivery_request");
  const token = source.indexOf("/rpc/claim_mailersend_delivery_v2");
  const replyRoute = source.indexOf("/rpc/get_mailersend_reply_to_for_delivery");
  const assertion = source.indexOf("/rpc/assert_mailersend_delivery_envelope");
  const egressFence = source.indexOf("/rpc/begin_mailersend_delivery_egress_v2");
  const provider = source.indexOf("https://api.mailersend.com/v1/email");
  assert.notEqual(authorize, -1);
  assert.notEqual(token, -1);
  assert.notEqual(replyRoute, -1);
  assert.notEqual(assertion, -1);
  assert.notEqual(egressFence, -1);
  assert.match(source, /claim_token/);
  assert.match(source, /p_attempt_id/);
  assert.match(source, /p_claim_token/);
  assert.match(source, /p_fence_epoch/);
  assert.notEqual(provider, -1);
  assert.ok(authorize < token, "authorization must happen before credential release");
  assert.ok(token < replyRoute, "reply routing token is created only after credential authorization");
  assert.ok(replyRoute < assertion, "reply routing token is validated by the envelope assertion");
  assert.ok(assertion < egressFence, "envelope assertion must precede the final egress fence");
  assert.ok(token < egressFence, "credential release must precede final egress fence");
  assert.ok(egressFence < provider, "final egress fence must precede provider HTTP request");
  assert.match(source, /authorized\.can_send !== true/);
});

test("all provider envelope fields come from authorization result", () => {
  for (const field of ["to", "from_email", "from_name", "subject", "html_body", "text_body", "reply_to"]) {
    assert.match(source, new RegExp("authorized\\." + field));
  }
  assert.match(source, /authorized\.provider/);
  assert.match(source, /toLowerCase\(\) !== "mailersend"/);
});

test("pre-egress failures are distinguishable from ambiguous post-egress outcomes", () => {
  assert.match(source, /henvalt_delivery_stage:\s*"pre_provider"/);
  assert.match(source, /henvalt_delivery_stage:\s*"provider_egress"/);
  assert.match(source, /egressStarted \? 502 : 409/);
  assert.match(source, /provider_transport_ambiguous/);
});

test("retry generations renew and revalidate the retry lease before egress", () => {
  const renew = source.indexOf("/rpc/renew_delivery_retry_job_lease");
  const token = source.indexOf("/rpc/claim_mailersend_delivery_v2");
  const mark = source.indexOf("/rpc/begin_mailersend_delivery_egress_v2");
  assert.notEqual(renew, -1);
  assert.ok(renew < token, "retry lease must be renewed before credential release");
  assert.ok(token < mark, "final egress fence follows credential and envelope checks");
  assert.match(source, /p_retry_job_id/);
  assert.match(source, /p_retry_worker_id/);
  assert.match(source, /p_generation_number/);
  assert.match(source, /retry_job_claim_lost/);
});

test("candidate Edge entrypoint delegates to the deployable handler", () => {
  const entry = readFileSync(
    new URL("../security/candidate-edge-functions/henvalt-mailersend-delivery/index.ts", import.meta.url),
    "utf8",
  );
  assert.match(entry, /createDeliveryHandler/);
  assert.match(entry, /Deno\.serve\(handler\)/);
  assert.match(entry, /supabase\/functions\/henvalt-mailersend-delivery\/handler\.mjs/);
});
