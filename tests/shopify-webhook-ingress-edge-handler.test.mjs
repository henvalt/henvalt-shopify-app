import test from "node:test";
import assert from "node:assert/strict";
import { createHmac, createHash } from "node:crypto";
import { handleShopifyWebhookIngress } from "../supabase/functions/henvalt-shopify-webhook-ingress/handler.mjs";

const shared = "staging-ingress-shared-secret-".padEnd(48, "x");
const service = "staging-service-role-key-".padEnd(60, "y");
const shopifySecret = "staging-shopify-app-secret";
const capability = "a".repeat(64);
const env = {
  SUPABASE_URL: "https://xidhtmrfvsgfmyltjuja.supabase.co",
  SUPABASE_SERVICE_ROLE_KEY: service,
  HENVALT_INGRESS_SHARED_SECRET: shared,
  SHOPIFY_API_SECRET: shopifySecret,
  HENVALT_STAGE_NO_SEND: "true",
};
const webhookId = "123e4567-e89b-42d3-a456-426614174000";
const replayId = "123e4567-e89b-42d3-a456-426614174001";
function request(body = '{"id":42}', authorization = "Bearer " + shared) {
  return new Request("https://staging.supabase.co/", {
    method: "POST",
    headers: {
      authorization,
      "content-type": "application/json",
      "x-shopify-shop-domain": "fixture-shop.myshopify.com",
      "x-shopify-topic": "checkouts/update",
      "x-shopify-hmac-sha256": createHmac("sha256", shopifySecret).update(body).digest("base64"),
      "x-henvalt-ingress-capability": capability,
      "x-shopify-webhook-id": "fixture-delivery",
      "x-shopify-event-id": "fixture-event",
    },
    body,
  });
}

test("rejects missing or invalid Worker shared secret before database call", async () => {
  let calls = 0;
  const response = await handleShopifyWebhookIngress(request('{"id":42}', "Bearer wrong"), env,
    async () => { calls++; throw new Error("must not call"); });
  assert.equal(response.status, 401);
  assert.equal(calls, 0);
});

test("rejects a production Supabase project in staging mode", async () => {
  const response = await handleShopifyWebhookIngress(request(), {
    ...env, SUPABASE_URL: "https://ocyplckdojdubyrsxcxa.supabase.co",
  }, async () => { throw new Error("must not call"); });
  assert.equal(response.status, 503);
});

test("calls only the service-role-only durable ingress RPC and maps confirmed acceptance", async () => {
  let captured;
  const raw = '{"id":42}';
  const response = await handleShopifyWebhookIngress(request(raw), env, async (url, init) => {
    captured = { url, init, body: JSON.parse(init.body) };
    return Response.json([{
      http_status: 200, result_status: "accepted", webhook_id: webhookId,
      replay_job_id: replayId, replay_job_status: "QUEUED",
      processing_status: "PROCESSING", correlation_id: webhookId,
    }]);
  });
  assert.equal(response.status, 200);
  assert.equal(captured.url, env.SUPABASE_URL + "/rest/v1/rpc/receive_shopify_webhook_capability_v1");
  assert.equal(captured.init.headers.authorization, "Bearer " + service);
  assert.equal(captured.init.headers["content-profile"], "henvalt");
  assert.equal(atob(captured.body.p_raw_body_base64), raw);
  assert.deepEqual(captured.body.p_payload, { id: 42 });
  assert.equal(captured.body.p_ingress_token_hash, createHash("sha256").update(capability).digest("hex"));
  assert.equal(captured.body.p_metadata.shopify_event_id, "fixture-event");
  const ack = await response.json();
  assert.equal(ack.replay_job_id, replayId);
  assert.equal(ack.replay_job_status, "QUEUED");
});

test("returns retryable 503 when the RPC cannot prove durable replay", async () => {
  const response = await handleShopifyWebhookIngress(request(), env,
    async () => Response.json([{
      http_status: 200, result_status: "accepted", webhook_id: webhookId,
      replay_job_id: null, replay_job_status: null,
    }]));
  assert.equal(response.status, 503);
});

test("rejects invalid Shopify body HMAC before database access", async () => {
  let calls = 0;
  const original = request();
  const headers = new Headers(original.headers);
  headers.set("x-shopify-hmac-sha256", "invalid-signature");
  const altered = new Request(original, { headers });
  const response = await handleShopifyWebhookIngress(altered, env,
    async () => { calls++; throw new Error("must not call"); });
  assert.equal(response.status, 401);
  assert.equal(calls, 0);
});

test("returns a duplicate acknowledgement only with a durable processed webhook", async () => {
  const response = await handleShopifyWebhookIngress(request(), env,
    async () => Response.json([{
      http_status: 200, result_status: "duplicate", webhook_id: webhookId,
      processing_status: "PROCESSED", correlation_id: webhookId,
    }]));
  assert.equal(response.status, 200);
  assert.equal((await response.json()).status, "duplicate");
});

test("rejects malformed payload before database access", async () => {
  let calls = 0;
  const response = await handleShopifyWebhookIngress(request("{"), env,
    async () => { calls++; throw new Error("must not call"); });
  assert.equal(response.status, 422);
  assert.equal(calls, 0);
});


test("rejects a missing or malformed per-connection capability before database access", async () => {
  for (const token of ["", "not-a-capability"]) {
    let calls = 0;
    const original = request();
    const headers = new Headers(original.headers);
    if (token) headers.set("x-henvalt-ingress-capability", token);
    else headers.delete("x-henvalt-ingress-capability");
    const response = await handleShopifyWebhookIngress(new Request(original, { headers }), env,
      async () => { calls++; throw new Error("must not call"); });
    assert.equal(response.status, 404);
    assert.equal(calls, 0);
  }
});

test("a format-valid but unknown capability is rejected by the connection lookup", async () => {
  const original = request();
  const headers = new Headers(original.headers);
  headers.set("x-henvalt-ingress-capability", "c".repeat(64));
  const response = await handleShopifyWebhookIngress(new Request(original, { headers }), env,
    async (_url, init) => {
      const body = JSON.parse(init.body);
      assert.equal(body.p_ingress_token_hash, createHash("sha256").update("c".repeat(64)).digest("hex"));
      return Response.json([{ http_status: 404, result_status: "unknown_connection" }]);
    });
  assert.equal(response.status, 404);
});

test("acknowledges a durably recorded delivery identity conflict with HTTP 200", async () => {
  const response = await handleShopifyWebhookIngress(request(), env,
    async () => Response.json([{
      http_status: 200, result_status: "delivery_identity_conflict",
      webhook_id: webhookId, processing_status: "CONFLICT",
    }]));
  assert.equal(response.status, 200);
  const ack = await response.json();
  assert.equal(ack.status, "delivery_identity_conflict");
  assert.equal(ack.webhook_id, webhookId);
  assert.equal(ack.processing_status, "CONFLICT");
});
