import test from "node:test";
import assert from "node:assert/strict";
import { createDeliveryHandler } from "../supabase/functions/henvalt-mailersend-delivery/handler.mjs";

const SUPABASE_URL = "https://supabase.invalid";
const SERVICE_KEY = "synthetic-service-role-key";
const TENANT_ID = "11111111-1111-4111-8111-111111111111";
const DELIVERY_ID = "22222222-2222-4222-8222-222222222222";
const INTERVENTION_ID = "33333333-3333-4333-8333-333333333333";
const RECOVERY_ID = "44444444-4444-4444-8444-444444444444";
const OPPORTUNITY_ID = "55555555-5555-4555-8555-555555555555";
const ATTEMPT_ID = "66666666-6666-4666-8666-666666666666";
const PROVIDER_TOKEN = "synthetic-mailersend-token-123456";
const CLAIM_TOKEN = "a".repeat(64);
const RETRY_JOB_ID = "77777777-7777-4777-8777-777777777777";
const RETRY_WORKER_ID = "recovery-worker-01";

function request(body, authorization = "Bearer " + SERVICE_KEY, method = "POST") {
  return new Request("https://edge.invalid/delivery", {
    method,
    headers: { authorization, "content-type": "application/json" },
    body: method === "POST" ? JSON.stringify(body) : undefined,
  });
}

function body(extra = {}) {
  return {
    tenant_id: TENANT_ID,
    delivery_request_id: DELIVERY_ID,
    ...extra,
  };
}

function responseJson(value, status = 200, headers = {}) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

const storedRequest = {
  id: DELIVERY_ID,
  tenant_id: TENANT_ID,
  intervention_id: INTERVENTION_ID,
  recovery_id: RECOVERY_ID,
  opportunity_id: OPPORTUNITY_ID,
  recipient_reference: "stored-recipient@example.invalid",
  idempotency_key: "stored-idempotency-key",
};

const authorized = {
  can_send: true,
  provider: "mailersend",
  to: "stored-recipient@example.invalid",
  from_email: "recovery@example.invalid",
  from_name: "HENVALT Test",
  reply_to: "reply@example.invalid",
  subject: "Stored recovery subject",
  html_body: "<p>Stored recovery content.</p>",
  text_body: "Stored recovery content.",
};

const claim = {
  provider_token: PROVIDER_TOKEN,
  claim_token: CLAIM_TOKEN,
  attempt_id: ATTEMPT_ID,
  fence_epoch: 4,
  lease_expires_at: "2026-12-05T12:02:00.000Z",
};

function harness(options = {}) {
  const calls = [];
  const renewResults = [...(options.renewResults || [true])];
  const fetchImpl = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    const path = String(url).replace(SUPABASE_URL, "");
    if (path.startsWith("/rest/v1/delivery_requests?")) {
      return options.lookupResponse || responseJson([storedRequest]);
    }
    if (path === "/rest/v1/rpc/authorize_delivery_request") {
      return options.authorizeResponse || responseJson(authorized);
    }
    if (path === "/rest/v1/rpc/renew_delivery_retry_job_lease") {
      return responseJson(renewResults.length ? renewResults.shift() : false);
    }
    if (path === "/rest/v1/rpc/claim_mailersend_delivery_v2") {
      return options.claimResponse || responseJson(claim);
    }
    if (path === "/rest/v1/rpc/get_mailersend_reply_to_for_delivery") {
      return options.replyResponse || responseJson("reply+token@inbound.henvalt.com");
    }
    if (path === "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
      return options.assertResponse || responseJson(true);
    }
    if (String(url) === "https://egress.invalid/send") {
      if (options.proxyThrows) throw new Error("synthetic egress proxy transport reset");
      return options.proxyResponse || responseJson(
        { message: "accepted", stage: "provider_egress", provider_message_id: "synthetic-provider-message-id" },
        202,
      );
    }
    if (String(url) === "https://api.mailersend.com/v1/email") {
      throw new Error("Edge Function must never call MailerSend directly");
    }
    throw new Error("Unexpected network request: " + url);
  };
  return {
    calls,
    handler: createDeliveryHandler({
      supabaseUrl: SUPABASE_URL,
      serviceRoleKey: SERVICE_KEY,
      egressProxyUrl: "https://egress.invalid/send",
      egressProxySecret: "synthetic-egress-secret",
      fetchImpl,
    }),
  };
}

test("method, configuration and service-role authentication fail closed", async (t) => {
  await t.test("OPTIONS is handled without network", async () => {
    const h = harness();
    const res = await h.handler(request({}, "Bearer " + SERVICE_KEY, "OPTIONS"));
    assert.equal(res.status, 204);
    assert.equal(h.calls.length, 0);
  });
  await t.test("missing service configuration", async () => {
    const handler = createDeliveryHandler({ supabaseUrl: "", serviceRoleKey: "", fetchImpl: async () => {
      throw new Error("must not fetch");
    } });
    const res = await handler(request(body()));
    assert.equal(res.status, 503);
    assert.equal((await res.json()).error, "delivery_service_not_configured");
  });
  await t.test("wrong service role", async () => {
    const h = harness();
    const res = await h.handler(request(body(), "Bearer wrong"));
    assert.equal(res.status, 401);
    assert.equal(h.calls.length, 0);
  });
});

test("caller supplies identity only; stored request and authorization supply the envelope", async () => {
  const h = harness();
  const res = await h.handler(request(body({
    to: "attacker@example.invalid",
    from_email: "attacker@example.invalid",
    subject: "caller-controlled subject",
    html_body: "<p>caller-controlled content</p>",
  })));
  assert.equal(res.status, 202);
  const authCall = h.calls.find(c => c.url.endsWith("/authorize_delivery_request"));
  assert.ok(authCall);
  assert.deepEqual(JSON.parse(authCall.init.body), {
    p_tenant_id: TENANT_ID,
    p_delivery_request_id: DELIVERY_ID,
    p_intervention_id: INTERVENTION_ID,
    p_recovery_id: RECOVERY_ID,
    p_opportunity_id: OPPORTUNITY_ID,
    p_recipient: storedRequest.recipient_reference,
    p_idempotency_key: storedRequest.idempotency_key,
  });
  const proxyCall = h.calls.find(c => c.url === "https://egress.invalid/send");
  assert.ok(proxyCall);
  const proxyPayload = JSON.parse(proxyCall.init.body);
  assert.equal(proxyPayload.mode, "v2");
  assert.equal(proxyPayload.provider_token, PROVIDER_TOKEN);
  assert.equal(proxyPayload.message.to[0].email, authorized.to);
  assert.equal(proxyPayload.message.from.email, authorized.from_email);
  assert.equal(proxyPayload.message.subject, authorized.subject);
  assert.equal(proxyPayload.message.html, authorized.html_body);
  assert.match(proxyCall.init.headers["x-henvalt-egress-signature"], /^[a-f0-9]{64}$/i);
  assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
  const payload = await res.json();
  assert.equal(payload.attempt_id, ATTEMPT_ID);
  assert.equal(payload.fence_epoch, 4);
  assert.equal(payload.henvalt_delivery_stage, "provider_egress");
});

test("authorization denial stops before credential claim and provider egress", async () => {
  const h = harness({ authorizeResponse: responseJson({ can_send: false, reason: "CONSENT_WITHDRAWN" }) });
  const res = await h.handler(request(body()));
  assert.equal(res.status, 409);
  assert.equal((await res.json()).reason, "CONSENT_WITHDRAWN");
  assert.ok(!h.calls.some(c => c.url.endsWith("/claim_mailersend_delivery_v2")));
  assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
});

test("retry lease loss before claim prevents credential release", async () => {
  const h = harness({ renewResults: [false] });
  const res = await h.handler(request(body({
    retry_job_id: RETRY_JOB_ID,
    retry_worker_id: RETRY_WORKER_ID,
    generation_number: 2,
  })));
  const result = await res.json();
  assert.equal(res.status, 409);
  assert.equal(result.retry_job_claim_lost, true);
  assert.ok(!h.calls.some(c => c.url.endsWith("/claim_mailersend_delivery_v2")));
  assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
});

test("lost delivery claim is a no-op and never records a second send", async () => {
  const h = harness({
    claimResponse: responseJson({ message: "DELIVERY_CLAIM_NOT_AVAILABLE" }, 409),
  });
  const res = await h.handler(request(body()));
  const result = await res.json();
  assert.equal(res.status, 409);
  assert.equal(result.delivery_claim_lost, true);
  assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
});

test("credential claim response is validated before reply routing or provider egress", async (t) => {
  for (const invalid of [
    { provider_token: "short", claim_token: CLAIM_TOKEN, attempt_id: ATTEMPT_ID, fence_epoch: 1 },
    { provider_token: PROVIDER_TOKEN, claim_token: "not-a-token", attempt_id: ATTEMPT_ID, fence_epoch: 1 },
    { provider_token: PROVIDER_TOKEN, claim_token: CLAIM_TOKEN, attempt_id: "not-uuid", fence_epoch: 1 },
  ]) {
    await t.test("invalid claim response", async () => {
      const h = harness({ claimResponse: responseJson(invalid) });
      const res = await h.handler(request(body()));
      assert.equal(res.status, 502);
      assert.ok(!h.calls.some(c => c.url.endsWith("/begin_mailersend_delivery_egress_v2")));
      assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
    });
  }
});

test("invalid stored envelope or failed assertion never reaches provider", async (t) => {
  await t.test("malformed authorized envelope", async () => {
    const h = harness({ authorizeResponse: responseJson({ ...authorized, to: "not-an-email" }) });
    const res = await h.handler(request(body()));
    assert.equal(res.status, 409);
    assert.ok(!h.calls.some(c => c.url.endsWith("/claim_mailersend_delivery_v2")));
    assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
  });
  await t.test("assertion fails after claim", async () => {
    const h = harness({ assertResponse: responseJson(false) });
    const res = await h.handler(request(body()));
    const result = await res.json();
    assert.equal(res.status, 409);
    assert.equal(result.attempt_id, ATTEMPT_ID);
    assert.equal(result.henvalt_delivery_stage, "pre_provider");
    assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
  });
});

test("final attempt-bound egress fence is required before MailerSend", async (t) => {
  await t.test("fence denial", async () => {
    const h = harness({ proxyResponse: responseJson({ error: "provider_egress_fence_rejected", stage: "pre_provider" }, 409) });
    const res = await h.handler(request(body()));
    const result = await res.json();
    assert.equal(res.status, 409);
    assert.equal(result.attempt_id, ATTEMPT_ID);
    assert.equal(result.henvalt_delivery_stage, "pre_provider");
    assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
    const proxy = h.calls.find(c => c.url === "https://egress.invalid/send");
    const proxyPayload = JSON.parse(proxy.init.body);
    assert.equal(proxyPayload.attempt_id, ATTEMPT_ID);
    assert.equal(proxyPayload.claim_token, CLAIM_TOKEN);
    assert.equal(proxyPayload.fence_epoch, 4);
    assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
  });
  await t.test("fence unavailable", async () => {
    const h = harness({ proxyResponse: responseJson({ error: "egress_database_or_authorization_failed", stage: "pre_provider" }, 503) });
    const res = await h.handler(request(body()));
    assert.equal(res.status, 503);
    assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
  });
});

test("retry identity reaches the locked final-egress worker and a denied fence stops the send", async () => {
  const h = harness({
    renewResults: [true],
    proxyResponse: responseJson({ error: "provider_egress_fence_rejected", stage: "pre_provider" }, 409),
  });
  const res = await h.handler(request(body({
    retry_job_id: RETRY_JOB_ID,
    retry_worker_id: RETRY_WORKER_ID,
    generation_number: 2,
  })));
  const result = await res.json();
  assert.equal(res.status, 409);
  assert.equal(result.henvalt_delivery_stage, "pre_provider");
  assert.equal(h.calls.filter(c => c.url.endsWith("/renew_delivery_retry_job_lease")).length, 1);
  const proxy = h.calls.find(c => c.url === "https://egress.invalid/send");
  const proxyPayload = JSON.parse(proxy.init.body);
  assert.equal(proxyPayload.retry_job_id, RETRY_JOB_ID);
  assert.equal(proxyPayload.retry_worker_id, RETRY_WORKER_ID);
  assert.equal(proxyPayload.generation_number, 2);
  assert.ok(!h.calls.some(c => c.url === "https://api.mailersend.com/v1/email"));
});

test("provider transport ambiguity is reported with the exact attempt identity", async () => {
  const h = harness({ proxyThrows: true });
  const res = await h.handler(request(body()));
  const result = await res.json();
  assert.equal(res.status, 502);
  assert.equal(result.attempt_id, ATTEMPT_ID);
  assert.equal(result.henvalt_delivery_stage, "provider_egress");
  assert.equal(result.error, "provider_transport_ambiguous");
});

test("successful provider response includes attempt identity and uses only server-derived content", async () => {
  const h = harness();
  const res = await h.handler(request(body()));
  assert.equal(res.status, 202);
  assert.equal(res.headers.get("x-message-id"), "synthetic-provider-message-id");
  const result = await res.json();
  assert.equal(result.attempt_id, ATTEMPT_ID);
  assert.equal(result.delivery_request_id, DELIVERY_ID);
  assert.equal(result.henvalt_delivery_stage, "provider_egress");
  const urls = h.calls.map(c => c.url);
  assert.deepEqual(urls, [
    SUPABASE_URL + "/rest/v1/delivery_requests?select=id,tenant_id,intervention_id,recovery_id,opportunity_id,recipient_reference,idempotency_key&id=eq." + DELIVERY_ID + "&tenant_id=eq." + TENANT_ID + "&limit=1",
    SUPABASE_URL + "/rest/v1/rpc/authorize_delivery_request",
    SUPABASE_URL + "/rest/v1/rpc/claim_mailersend_delivery_v2",
    SUPABASE_URL + "/rest/v1/rpc/get_mailersend_reply_to_for_delivery",
    SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope",
    "https://egress.invalid/send",
  ]);
});
