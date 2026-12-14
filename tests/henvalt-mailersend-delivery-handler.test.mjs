import test from "node:test";
import assert from "node:assert/strict";
import { createDeliveryHandler as createRawDeliveryHandler } from "../supabase/functions/henvalt-mailersend-delivery/handler.mjs";
import { createLockedEgress } from "../supabase/functions/henvalt-mailersend-delivery/locked-egress.mjs";
const createDeliveryHandler = options => createRawDeliveryHandler({ withAuthorizedEgress: createLockedEgress({transaction: async work => work(async input => input.claimedToken)}), ...options });

const SUPABASE_URL = "https://supabase.invalid";
const SERVICE_KEY = "synthetic-service-role-key";
const TENANT_ID = "11111111-1111-4111-8111-111111111111";
const DELIVERY_ID = "22222222-2222-4222-8222-222222222222";
const PROVIDER_TOKEN = "synthetic-mailersend-token-123456";

function request(body, authorization = "Bearer " + SERVICE_KEY, method = "POST") {
  return new Request("https://edge.invalid/delivery", {
    method,
    headers: { authorization, "content-type": "application/json" },
    body: method === "POST" ? JSON.stringify(body) : undefined,
  });
}

function validBody() {
  return {
    tenant_id: TENANT_ID,
    delivery_request_id: DELIVERY_ID,
    to: "merchant-test@example.invalid",
    from_email: "recovery@example.invalid",
    from_name: "HENVALT Test",
    subject: "Synthetic delivery test",
    html_body: "<p>This message must never leave the mocked provider boundary.</p>",
    text_body: "This message must never leave the mocked provider boundary.",
  };
}

test("closed interlock / unavailable credential fails before provider egress", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url, init) => {
      calls.push({ url, init });
      assert.equal(url, SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery");
      return new Response(JSON.stringify({ message: "HENVALT_PROVIDER_SENDING_DISABLED" }), { status: 403 });
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), { error: "tenant_provider_credential_unavailable", henvalt_delivery_stage: "pre_provider" });
  assert.equal(calls.length, 1, "only the credential-release RPC may be called");
  assert.ok(!calls.some((call) => call.url === "https://api.mailersend.com/v1/email"));
});

test("missing, malformed or unavailable token never reaches the provider", async (t) => {
  for (const [name, tokenResponse] of [
    ["missing token", new Response("null", { status: 200 })],
    ["malformed token", new Response(JSON.stringify({ token: "not-a-string" }), { status: 200 })],
    ["short token", new Response(JSON.stringify("short"), { status: 200 })],
    ["RPC error", new Response("{}", { status: 503 })],
  ]) {
    await t.test(name, async () => {
      const urls = [];
      const handler = createDeliveryHandler({
        supabaseUrl: SUPABASE_URL,
        serviceRoleKey: SERVICE_KEY,
        fetchImpl: async (url) => { urls.push(url); return tokenResponse; },
      });
      const response = await handler(request(validBody()));
      assert.equal(response.status, 409);
      assert.equal(urls.length, 1);
      assert.ok(!urls.includes("https://api.mailersend.com/v1/email"));
      assert.equal((await response.clone().json()).henvalt_delivery_stage, "pre_provider");
    });
  }
});

test("credential and envelope RPC transport failures are marked pre-provider", async (t) => {
  await t.test("credential RPC throws", async () => {
    let calls = 0;
    const handler = createDeliveryHandler({
      supabaseUrl: SUPABASE_URL,
      serviceRoleKey: SERVICE_KEY,
      fetchImpl: async () => { calls++; throw new Error("synthetic Supabase timeout"); },
    });
    const response = await handler(request(validBody()));
    assert.equal(response.status, 500);
    assert.equal((await response.json()).henvalt_delivery_stage, "pre_provider");
    assert.equal(calls, 1);
  });
  await t.test("envelope RPC throws after token claim", async () => {
    let calls = 0;
    const handler = createDeliveryHandler({
      supabaseUrl: SUPABASE_URL,
      serviceRoleKey: SERVICE_KEY,
      fetchImpl: async (url) => {
        calls++;
        if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
          return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
        }
        throw new Error("synthetic envelope RPC timeout");
      },
    });
    const response = await handler(request(validBody()));
    assert.equal(response.status, 500);
    assert.equal((await response.json()).henvalt_delivery_stage, "pre_provider");
    assert.equal(calls, 2);
  });
});

test("authorized synthetic request reaches only the injected provider stub", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url, init) => {
      calls.push({ url, init });
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("true", { status: 200 });
      }
      assert.equal(url, "https://api.mailersend.com/v1/email");
      return new Response(JSON.stringify({ message: "accepted" }), {
        status: 202,
        headers: { "x-message-id": "synthetic-provider-message-id" },
      });
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 202);
  assert.equal(response.headers.get("x-message-id"), "synthetic-provider-message-id");
  assert.deepEqual(await response.json(), { message: "accepted", henvalt_delivery_stage: "provider_response" });
  assert.equal(calls.length, 4);
  assert.equal(calls[0].url, SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery");
  assert.equal(calls[1].url, SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope");
  assert.deepEqual(JSON.parse(calls[1].init.body), {
    p_tenant_id: TENANT_ID,
    p_delivery_request_id: DELIVERY_ID,
    p_to: "merchant-test@example.invalid",
    p_from_email: "recovery@example.invalid",
    p_from_name: "HENVALT Test",
    p_reply_to: "recovery@example.invalid",
    p_subject: "Synthetic delivery test",
    p_html_body: "<p>This message must never leave the mocked provider boundary.</p>",
    p_text_body: "This message must never leave the mocked provider boundary.",
  });
  assert.equal(calls[2].url, SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started");
  assert.deepEqual(JSON.parse(calls[2].init.body), {
    p_tenant_id: TENANT_ID,
    p_delivery_request_id: DELIVERY_ID,
  });
  assert.equal(calls[3].url, "https://api.mailersend.com/v1/email");
  assert.equal(calls[3].init.headers.authorization, "Bearer " + PROVIDER_TOKEN);
  const payload = JSON.parse(calls[3].init.body);
  assert.equal(payload.to[0].email, "merchant-test@example.invalid");
  assert.ok(payload.tags.includes("tenant:" + TENANT_ID));
  assert.ok(payload.tags.includes("delivery:" + DELIVERY_ID));
});


test("durable egress fence rejection blocks MailerSend even after envelope authorization", async (t) => {
  for (const [name, response] of [
    ["RPC denial", new Response("false", { status: 200 })],
    ["RPC unavailable", new Response("{}", { status: 503 })],
  ]) {
    await t.test(name, async () => {
      const calls = [];
      const handler = createDeliveryHandler({
        supabaseUrl: SUPABASE_URL,
        serviceRoleKey: SERVICE_KEY,
        fetchImpl: async (url) => {
          calls.push(url);
          if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
            return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
          }
          if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
            return new Response("true", { status: 200 });
          }
          if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") return response;
          throw new Error("provider must remain unreachable when egress fence is denied");
        },
      });
      const result = await handler(request(validBody()));
      assert.equal(result.status, 409);
      assert.equal((await result.json()).henvalt_delivery_stage, "pre_provider");
      assert.equal(calls.length, 3);
      assert.equal(calls[2], SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started");
      assert.ok(!calls.includes("https://api.mailersend.com/v1/email"));
    });
  }
});

test("service configuration failure is explicitly marked pre-provider", async () => {
  const handler = createDeliveryHandler({
    supabaseUrl: "",
    serviceRoleKey: "",
    fetchImpl: async () => { throw new Error("must not fetch"); },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), {
    error: "delivery_service_not_configured",
    henvalt_delivery_stage: "pre_provider",
  });
});

test("provider response cannot forge the pre-provider quota-release marker", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url) => {
      calls.push(url);
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("true", { status: 200 });
      }
      return new Response(JSON.stringify({
        error: "provider_conflict",
        henvalt_delivery_stage: "pre_provider",
      }), { status: 409 });
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 409);
  const body = await response.json();
  assert.equal(body.error, "provider_conflict");
  assert.equal(body.henvalt_delivery_stage, "provider_response");
  assert.equal(calls.length, 4);
  assert.equal(calls[3], "https://api.mailersend.com/v1/email");
});

test("invalid service credential and invalid input are rejected before any fetch", async () => {
  let calls = 0;
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async () => { calls++; throw new Error("unexpected fetch"); },
  });
  const unauthorized = await handler(request(validBody(), "Bearer wrong-key"));
  assert.equal(unauthorized.status, 401);
  const invalid = await handler(request({ ...validBody(), to: "not-an-email" }));
  assert.equal(invalid.status, 400);
  assert.equal(calls, 0);
});

test("database envelope mismatch blocks provider egress even after token claim", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url) => {
      calls.push(url);
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("false", { status: 200 });
      }
      throw new Error("provider egress must not occur");
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), { error: "delivery_envelope_not_authorized", henvalt_delivery_stage: "pre_provider" });
  assert.deepEqual(calls, [
    SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery",
    SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope",
  ]);
});

test("provider transport failure is marked ambiguous and not retried automatically", async () => {
  let providerCalls = 0;
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url) => {
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("true", { status: 200 });
      }
      providerCalls++;
      throw new Error("synthetic provider transport failure");
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 502);
  assert.deepEqual(await response.json(), { error: "provider_transport_ambiguous" });
  assert.equal(providerCalls, 1);
});


test("all credential, authorization and provider requests refuse redirects", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url, init) => {
      calls.push({ url, init });
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("true", { status: 200 });
      }
      throw new TypeError("redirect mode error: provider attempted a redirect");
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 502);
  assert.deepEqual(await response.json(), { error: "provider_transport_ambiguous" });
  assert.equal(calls.length, 4);
  assert.ok(calls.every((call) => call.init.redirect === "error"));
  assert.equal(calls[3].url, "https://api.mailersend.com/v1/email");
});


test("ambiguous egress-fence RPC transport failure never falls through to MailerSend", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url) => {
      calls.push(url);
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        throw new Error("synthetic egress fence response lost after possible commit");
      }
      throw new Error("MailerSend must remain unreachable after an ambiguous fence RPC");
    },
  });
  const response = await handler(request(validBody()));
  assert.equal(response.status, 500);
  assert.deepEqual(await response.json(), {
    error: "delivery_preflight_failed",
    henvalt_delivery_stage: "pre_provider",
  });
  assert.deepEqual(calls, [
    SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery",
    SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope",
    SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started",
  ]);
  assert.ok(!calls.includes("https://api.mailersend.com/v1/email"));
});


function validRetryBody() {
  return {
    ...validBody(),
    delivery_generation_retry: true,
    retry_job_id: "33333333-3333-4333-8333-333333333333",
    retry_worker_id: "retry-worker-test",
    retry_generation_number: 2,
  };
}

test("retry worker lease is checked before credential release", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url, init) => {
      calls.push({ url, init });
      assert.equal(url, SUPABASE_URL + "/rest/v1/rpc/renew_delivery_retry_job_lease");
      return new Response("false", { status: 200 });
    },
  });
  const response = await handler(request(validRetryBody()));
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), {
    error: "delivery_retry_job_claim_invalid",
    state: "REJECTED",
    failure_category: "RETRY_JOB_CLAIM_LOST",
    retry_job_claim_lost: true,
  });
  assert.equal(calls.length, 1);
  assert.ok(!calls.some((call) => call.url.endsWith("/get_mailersend_token_for_delivery")));
  assert.ok(!calls.some((call) => call.url === "https://api.mailersend.com/v1/email"));
  assert.deepEqual(JSON.parse(calls[0].init.body), {
    p_tenant_id: TENANT_ID,
    p_delivery_request_id: DELIVERY_ID,
    p_retry_job_id: "33333333-3333-4333-8333-333333333333",
    p_retry_worker_id: "retry-worker-test",
    p_generation_number: 2,
  });
});

test("retry delivery revalidates exact job lease at final egress and sends only after both checks", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url, init) => {
      calls.push({ url, init });
      if (url === SUPABASE_URL + "/rest/v1/rpc/renew_delivery_retry_job_lease") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("true", { status: 200 });
      }
      if (url === "https://api.mailersend.com/v1/email") {
        return new Response(JSON.stringify({ message_id: "provider-retry-message" }), { status: 202 });
      }
      throw new Error("unexpected retry delivery URL: " + url);
    },
  });
  const response = await handler(request(validRetryBody()));
  assert.equal(response.status, 202);
  const urls = calls.map((call) => call.url);
  assert.deepEqual(urls, [
    SUPABASE_URL + "/rest/v1/rpc/renew_delivery_retry_job_lease",
    SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery",
    SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope",
    SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started",
    "https://api.mailersend.com/v1/email",
  ]);
  assert.deepEqual(JSON.parse(calls[3].init.body), {
    p_tenant_id: TENANT_ID,
    p_delivery_request_id: DELIVERY_ID,
    p_retry_job_id: "33333333-3333-4333-8333-333333333333",
    p_retry_worker_id: "retry-worker-test",
    p_generation_number: 2,
  });
});

test("retry lease lost between preflight and final egress never calls the provider", async () => {
  const calls = [];
  const handler = createDeliveryHandler({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_KEY,
    fetchImpl: async (url) => {
      calls.push(url);
      if (url === SUPABASE_URL + "/rest/v1/rpc/renew_delivery_retry_job_lease") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/get_mailersend_token_for_delivery") {
        return new Response(JSON.stringify(PROVIDER_TOKEN), { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/assert_mailersend_delivery_envelope") {
        return new Response("true", { status: 200 });
      }
      if (url === SUPABASE_URL + "/rest/v1/rpc/mark_mailersend_provider_egress_started") {
        return new Response("false", { status: 200 });
      }
      throw new Error("provider must remain unreachable after final retry lease loss");
    },
  });
  const response = await handler(request(validRetryBody()));
  assert.equal(response.status, 409);
  assert.deepEqual(await response.json(), {
    error: "delivery_retry_job_claim_invalid",
    state: "REJECTED",
    failure_category: "RETRY_JOB_CLAIM_LOST",
    retry_job_claim_lost: true,
  });
  assert.equal(calls.length, 4);
  assert.ok(!calls.includes("https://api.mailersend.com/v1/email"));
});

test("missing direct transaction guard fails closed before any RPC", async () => {
  let calls = 0;
  const handler = createRawDeliveryHandler({supabaseUrl: SUPABASE_URL, serviceRoleKey: SERVICE_KEY,
    fetchImpl: async () => { calls++; throw Error("must not fetch"); }});
  const r = await handler(request(validBody()));
  assert.equal(r.status,503); assert.equal(calls,0);
});

test("revoked final authorization, changed token or transaction failure never reaches provider", async t => {
  for (const [name, authorize] of [
    ["connection revoked", async () => null],
    ["consent revoked", async () => null],
    ["emergency stop", async () => null],
    ["sender or provider changed", async () => "different-synthetic-token-123456"],
    ["SQL lock unavailable", async () => { throw Error("lock not available"); }],
  ]) await t.test(name, async () => {
    let providerCalls = 0;
    const handler = createRawDeliveryHandler({supabaseUrl:SUPABASE_URL, serviceRoleKey:SERVICE_KEY,
      withAuthorizedEgress:createLockedEgress({transaction:async work=>work(authorize)}),
      fetchImpl:async url=>{
        if(url.endsWith("/get_mailersend_token_for_delivery")) return new Response(JSON.stringify(PROVIDER_TOKEN));
        if(url.endsWith("/assert_mailersend_delivery_envelope")||url.endsWith("/mark_mailersend_provider_egress_started")) return new Response("true");
        providerCalls++; throw Error("must not dispatch");
      }});
    const r = await handler(request(validBody()));
    assert.equal(r.status,409); assert.equal(providerCalls,0);
    assert.equal((await r.json()).henvalt_delivery_stage,"pre_provider");
  });
});

test("provider stub runs inside the direct transaction, not after commit", async () => {
  let open=false,providerCalls=0;
  const handler=createRawDeliveryHandler({supabaseUrl:SUPABASE_URL,serviceRoleKey:SERVICE_KEY,
    withAuthorizedEgress:createLockedEgress({transaction:async work=>{
      open=true; try{return await work(async()=>PROVIDER_TOKEN);}finally{open=false;}
    }}),
    fetchImpl:async (url,options)=>{
      if(url.endsWith("/get_mailersend_token_for_delivery")) return new Response(JSON.stringify(PROVIDER_TOKEN));
      if(url.endsWith("/assert_mailersend_delivery_envelope")||url.endsWith("/mark_mailersend_provider_egress_started")) return new Response("true");
      assert.equal(open,true); assert.ok(options.signal); providerCalls++;
      return new Response("{}",{status:202});
    }});
  assert.equal((await handler(request(validBody()))).status,202);
  assert.equal(open,false); assert.equal(providerCalls,1);
});
