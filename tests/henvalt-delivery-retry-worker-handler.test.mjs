import test from "node:test";
import assert from "node:assert/strict";
import { createDeliveryRetryWorkerHandler, STAGING_SUPABASE_URL, WORKER_ID } from "../supabase/functions/henvalt-delivery-retry-worker/handler.mjs";

const key = "service-role-test-key";
const tenantId = "11111111-1111-4111-8111-111111111111";
const interventionId = "22222222-2222-4222-8222-222222222222";
const deliveryId = "33333333-3333-4333-8333-333333333333";
const jobId = "44444444-4444-4444-8444-444444444444";
const attemptId = "55555555-5555-4555-8555-555555555555";
const request = (token = key) => new Request("https://staging.test/functions/v1/henvalt-delivery-retry-worker", {
  method: "POST", headers: token ? { authorization: "Bearer " + token } : {},
});
const create = (fetchImpl) => createDeliveryRetryWorkerHandler({
  supabaseUrl: STAGING_SUPABASE_URL, serviceRoleKey: key, fetchImpl,
});
const path = (url) => new URL(url).pathname;

test("rejects unauthenticated requests and production configuration before database access", async () => {
  let calls = 0;
  const handler = create(async () => { calls++; throw new Error("unexpected"); });
  assert.equal((await handler(new Request("https://staging.test", { method: "GET" }))).status, 405);
  assert.equal((await handler(request("wrong"))).status, 401);
  const production = createDeliveryRetryWorkerHandler({
    supabaseUrl: "https://ocyplckdojdubyrsxcxa.supabase.co",
    serviceRoleKey: key,
    fetchImpl: async () => { calls++; throw new Error("unexpected"); },
  });
  assert.equal((await production(request())).status, 503);
  assert.equal(calls, 0);
});

test("provider interlock is checked before claim_next_job", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    calls.push(path(url));
    if (path(url).endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: false }]);
    throw new Error("must not claim while paused");
  });
  const response = await handler(request());
  assert.deepEqual(await response.json(), { state: "PAUSED", reason: "provider_sending_disabled" });
  assert.deepEqual(calls, ["/rest/v1/provider_send_control"]);
});

test("claims only retry-generation jobs and returns IDLE when queue is empty", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    calls.push({ path: path(url), body: options.body && JSON.parse(options.body) });
    if (path(url).endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: true }]);
    if (path(url).endsWith("/rpc/claim_next_job")) return Response.json([]);
    throw new Error("unexpected " + url);
  });
  const response = await handler(request());
  assert.deepEqual(await response.json(), { state: "IDLE", processed: 0 });
  assert.deepEqual(calls[1].body, { p_worker_id: WORKER_ID, p_job_types: ["execute_delivery_retry_generation"] });
});

test("claims and authorizes the exact generation lease before protected provider dispatch", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    const p = path(url);
    const body = options.body ? JSON.parse(options.body) : null;
    calls.push({ path: p, body });
    if (p.endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: true }]);
    if (p.endsWith("/rpc/claim_next_job")) return Response.json([{
      id: jobId, job_type: "execute_delivery_retry_generation", status: "CLAIMED",
      locked_by: WORKER_ID, payload: {
        tenant_id: tenantId, intervention_id: interventionId,
        delivery_request_id: deliveryId, generation_number: 2,
      },
    }]);
    if (p.endsWith("/rpc/load_delivery_retry_envelope")) return Response.json([{
      delivery_request_id: deliveryId, tenant_id: tenantId, intervention_id: interventionId,
      recovery_id: "66666666-6666-4666-8666-666666666666",
      opportunity_id: "77777777-7777-4777-8777-777777777777",
      message_id: "88888888-8888-4888-8888-888888888888",
      channel: "EMAIL", delivery_mode: "HENVALT_MANAGED",
      recipient: "customer@example.test", subject: "A note for you",
      html_body: "<html><body>Hello</body></html>", text_body: "Hello",
      tracking_token: "token", idempotency_key: "retry-idempotency",
      correlation_id: "99999999-9999-4999-8999-999999999999",
    }]);
    if (p.endsWith("/rpc/get_intervention_delivery_context")) return Response.json([{
      intervention_id: interventionId, tenant_id: tenantId, recovery_id: "66666666-6666-4666-8666-666666666666",
      opportunity_id: "77777777-7777-4777-8777-777777777777",
      channel: "EMAIL", provider: "MAILERSEND", sender_reference: "hello@store.example",
    }]);
    if (p === "/rest/v1/tenants") return Response.json([{ settings: {} }]);
    if (p === "/rest/v1/sending_identities") return Response.json([{
      sender_reference: "hello@store.example", metadata: { reply_to: "support@store.example", from_name: "Example Store" },
    }]);
    if (p.endsWith("/rpc/authorize_delivery_request_with_retry_lease")) {
      assert.equal(body.p_retry_job_id, jobId);
      assert.equal(body.p_retry_worker_id, WORKER_ID);
      assert.equal(body.p_generation_number, 2);
      return Response.json({ can_send: true });
    }
    if (p.endsWith("/rpc/render_sender_identity_footer")) return Response.json("<html><body>Hello</body></html>");
    if (p.endsWith("/functions/v1/henvalt-mailersend-delivery")) {
      assert.equal(body.retry_job_id, jobId);
      assert.equal(body.retry_worker_id, WORKER_ID);
      assert.equal(body.generation_number, 2);
      assert.equal(body.to, "customer@example.test");
      return new Response(JSON.stringify({ message_id: "provider-message", henvalt_delivery_stage: "provider_response" }), {
        status: 202, headers: { "content-type": "application/json", "x-message-id": "provider-message" },
      });
    }
    if (p.endsWith("/rpc/record_delivery_result")) {
      assert.equal(body.p_state, "ACCEPTED");
      assert.equal(body.p_provider_message_id, "provider-message");
      return Response.json(attemptId);
    }
    if (p.endsWith("/rpc/complete_job")) {
      assert.deepEqual(body, { p_job_id: jobId, p_worker_id: WORKER_ID });
      return Response.json(true);
    }
    throw new Error("unexpected " + url);
  });
  const response = await handler(request());
  const resultBody = await response.json();
  assert.equal(response.status, 200, JSON.stringify(resultBody));
  assert.deepEqual(resultBody, { state: "ACCEPTED", attempt_id: attemptId, job_completed: true });
  const claimIndex = calls.findIndex(c => c.path.endsWith("/rpc/claim_next_job"));
  const authIndex = calls.findIndex(c => c.path.endsWith("/rpc/authorize_delivery_request_with_retry_lease"));
  const providerIndex = calls.findIndex(c => c.path.endsWith("/functions/v1/henvalt-mailersend-delivery"));
  const recordIndex = calls.findIndex(c => c.path.endsWith("/rpc/record_delivery_result"));
  const completeIndex = calls.findIndex(c => c.path.endsWith("/rpc/complete_job"));
  assert.ok(claimIndex < authIndex && authIndex < providerIndex && providerIndex < recordIndex && recordIndex < completeIndex);
});

test("ambiguous provider transport is recorded UNKNOWN and the retry job is completed, not replayed", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    const p = path(url);
    const body = options.body ? JSON.parse(options.body) : null;
    calls.push({ path: p, body });
    if (p.endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: true }]);
    if (p.endsWith("/rpc/claim_next_job")) return Response.json([{
      id: jobId, job_type: "execute_delivery_retry_generation", status: "CLAIMED",
      locked_by: WORKER_ID, payload: { tenant_id: tenantId, intervention_id: interventionId, delivery_request_id: deliveryId, generation_number: 3 },
    }]);
    if (p.endsWith("/rpc/load_delivery_retry_envelope")) return Response.json([{
      delivery_request_id: deliveryId, tenant_id: tenantId, intervention_id: interventionId,
      recovery_id: "66666666-6666-4666-8666-666666666666", opportunity_id: "77777777-7777-4777-8777-777777777777",
      channel: "EMAIL", delivery_mode: "HENVALT_MANAGED", recipient: "customer@example.test",
      subject: "Subject", html_body: "<p>Hi</p>", text_body: "Hi", idempotency_key: "idem",
      correlation_id: null,
    }]);
    if (p.endsWith("/rpc/get_intervention_delivery_context")) return Response.json([{
      intervention_id: interventionId, tenant_id: tenantId, channel: "EMAIL", provider: "MAILERSEND", sender_reference: "hello@store.example",
    }]);
    if (p === "/rest/v1/tenants") return Response.json([{ settings: {} }]);
    if (p === "/rest/v1/sending_identities") return Response.json([{ sender_reference: "hello@store.example", metadata: {} }]);
    if (p.endsWith("/rpc/authorize_delivery_request_with_retry_lease")) return Response.json({ can_send: true });
    if (p.endsWith("/rpc/render_sender_identity_footer")) return Response.json("<p>Hi</p>");
    if (p.endsWith("/functions/v1/henvalt-mailersend-delivery")) return Response.json({ error: "provider_transport_ambiguous" }, { status: 502 });
    if (p.endsWith("/rpc/record_delivery_result")) {
      assert.equal(body.p_state, "UNKNOWN");
      assert.equal(body.p_retryable, false);
      return Response.json(attemptId);
    }
    if (p.endsWith("/rpc/complete_job")) return Response.json(true);
    throw new Error("unexpected " + url);
  });
  const response = await handler(request());
  const resultBody = await response.json();
  assert.equal(response.status, 200, JSON.stringify(resultBody));
  assert.deepEqual(resultBody, { state: "UNKNOWN", attempt_id: attemptId, job_completed: true });
  assert.equal(calls.filter(c => c.path.endsWith("/functions/v1/henvalt-mailersend-delivery")).length, 1);
});

test("authorization denial dead-letters the claimed job and never calls provider", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    const p = path(url);
    const body = options.body ? JSON.parse(options.body) : null;
    calls.push({ path: p, body });
    if (p.endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: true }]);
    if (p.endsWith("/rpc/claim_next_job")) return Response.json([{
      id: jobId, job_type: "execute_delivery_retry_generation", status: "CLAIMED",
      locked_by: WORKER_ID, payload: { tenant_id: tenantId, intervention_id: interventionId, delivery_request_id: deliveryId, generation_number: 2 },
    }]);
    if (p.endsWith("/rpc/load_delivery_retry_envelope")) return Response.json([{
      delivery_request_id: deliveryId, tenant_id: tenantId, intervention_id: interventionId,
      recovery_id: "66666666-6666-4666-8666-666666666666", opportunity_id: "77777777-7777-4777-8777-777777777777",
      channel: "EMAIL", delivery_mode: "HENVALT_MANAGED", recipient: "customer@example.test",
      subject: "Subject", html_body: "<p>Hi</p>", text_body: "Hi", idempotency_key: "idem",
    }]);
    if (p.endsWith("/rpc/get_intervention_delivery_context")) return Response.json([{
      intervention_id: interventionId, tenant_id: tenantId, channel: "EMAIL", provider: "MAILERSEND", sender_reference: "hello@store.example",
    }]);
    if (p === "/rest/v1/tenants") return Response.json([{ settings: {} }]);
    if (p === "/rest/v1/sending_identities") return Response.json([{ sender_reference: "hello@store.example", metadata: {} }]);
    if (p.endsWith("/rpc/authorize_delivery_request_with_retry_lease")) return Response.json({ can_send: false, reason: "RETRY_JOB_CLAIM_LOST" });
    if (p.endsWith("/rpc/dead_letter_job")) return Response.json(true);
    throw new Error("provider must not be reached");
  });
  const response = await handler(request());
  const resultBody = await response.json();
  assert.equal(response.status, 409, JSON.stringify(resultBody));
  assert.deepEqual(resultBody, { state: "BLOCKED", reason: "retry_authorization_denied" });
  assert.equal(calls.some(c => c.path.endsWith("/functions/v1/henvalt-mailersend-delivery")), false);
});

test("fails closed if the staging URL does not match the pinned project", async () => {
  let calls = 0;
  const handler = createDeliveryRetryWorkerHandler({
    supabaseUrl: "https://ocyplckdojdubyrsxcxa.supabase.co", serviceRoleKey: key,
    fetchImpl: async () => { calls++; throw new Error("unexpected"); },
  });
  assert.equal((await handler(request())).status, 503);
  assert.equal(calls, 0);
});


test("does not replay after provider acceptance when durable result recording fails", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    const p = path(url);
    const body = options.body ? JSON.parse(options.body) : null;
    calls.push({ path: p, body });
    if (p.endsWith("/provider_send_control")) return Response.json([{ provider_sending_enabled: true }]);
    if (p.endsWith("/rpc/claim_next_job")) return Response.json([{
      id: jobId, job_type: "execute_delivery_retry_generation", status: "CLAIMED",
      locked_by: WORKER_ID, payload: { tenant_id: tenantId, intervention_id: interventionId, delivery_request_id: deliveryId, generation_number: 2 },
    }]);
    if (p.endsWith("/rpc/load_delivery_retry_envelope")) return Response.json([{
      delivery_request_id: deliveryId, tenant_id: tenantId, intervention_id: interventionId,
      recovery_id: "66666666-6666-4666-8666-666666666666", opportunity_id: "77777777-7777-4777-8777-777777777777",
      channel: "EMAIL", delivery_mode: "HENVALT_MANAGED", recipient: "customer@example.test",
      subject: "Subject", html_body: "<p>Hi</p>", text_body: "Hi", idempotency_key: "idem",
    }]);
    if (p.endsWith("/rpc/get_intervention_delivery_context")) return Response.json([{
      intervention_id: interventionId, tenant_id: tenantId, channel: "EMAIL", provider: "MAILERSEND", sender_reference: "hello@store.example",
    }]);
    if (p === "/rest/v1/tenants") return Response.json([{ settings: {} }]);
    if (p === "/rest/v1/sending_identities") return Response.json([{ sender_reference: "hello@store.example", metadata: {} }]);
    if (p.endsWith("/rpc/authorize_delivery_request_with_retry_lease")) return Response.json({ can_send: true });
    if (p.endsWith("/rpc/render_sender_identity_footer")) return Response.json("<p>Hi</p>");
    if (p.endsWith("/functions/v1/henvalt-mailersend-delivery")) return new Response(JSON.stringify({
      message_id: "accepted-message", henvalt_delivery_stage: "provider_response",
    }), { status: 202, headers: { "content-type": "application/json", "x-message-id": "accepted-message" } });
    if (p.endsWith("/rpc/record_delivery_result")) return Response.json(null);
    if (p.endsWith("/rpc/dead_letter_job")) return Response.json(true);
    throw new Error("unexpected " + url);
  });
  const response = await handler(request());
  const resultBody = await response.json();
  assert.equal(response.status, 503, JSON.stringify(resultBody));
  assert.equal(resultBody.state, "MANUAL_RECONCILIATION");
  assert.equal(calls.filter(c => c.path.endsWith("/functions/v1/henvalt-mailersend-delivery")).length, 1);
  assert.equal(calls.some(c => c.path.endsWith("/rpc/retry_job")), false);
  assert.equal(calls.some(c => c.path.endsWith("/rpc/dead_letter_job")), true);
});
