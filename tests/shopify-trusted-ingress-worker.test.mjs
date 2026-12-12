import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { webcrypto } from "node:crypto";
if (!globalThis.crypto) globalThis.crypto = webcrypto;

const source = await readFile(new URL("../cloudflare/worker.js", import.meta.url), "utf8");
const { default: worker } = await import(`data:text/javascript;base64,${Buffer.from(source).toString("base64")}`);

const webhookId = "a1b2c3d4-e5f6-4789-8123-123456789abc";
const replayJobId = "b1b2c3d4-e5f6-4789-8123-123456789abc";

async function headers(body, extra = {}) {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode("test-secret"), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(body)));
  return {
    "x-shopify-shop-domain": "example.myshopify.com",
    "x-shopify-topic": "orders/create",
    "x-shopify-hmac-sha256": Buffer.from(sig).toString("base64"),
    "x-shopify-webhook-id": "delivery-123",
    ...extra
  };
}
const req = (h, body) => new Request("https://ingress.example/shopify/webhooks", { method: "POST", headers: h, body });
const env = {
  SHOPIFY_API_SECRET: "test-secret",
  SHOPIFY_INGRESS_RECEIPT_URL: "https://receipt.example/receive",
  SHOPIFY_INGRESS_RECEIPT_TOKEN: "test-token",
  N8N_INGEST_URL: "https://legacy-n8n.example"
};
const acceptedReceipt = (overrides = {}) => ({
  status: "accepted",
  webhook_id: webhookId,
  replay_job_id: replayJobId,
  replay_job_state: "QUEUED",
  ...overrides
});

test("event ID is never used as a delivery-ID fallback", async () => {
  let calls = 0; globalThis.fetch = async () => { calls++; throw Error("unexpected"); };
  const body = '{"id":1}', h = await headers(body);
  delete h["x-shopify-webhook-id"]; h["x-shopify-event-id"] = "event-1";
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 400); assert.equal(calls, 0);
});

test("legacy n8n URL is not used when trusted receipt endpoint is unconfigured", async () => {
  let calls = 0; globalThis.fetch = async () => { calls++; throw Error("unexpected"); };
  const body = '{"id":1}', h = await headers(body);
  const r = await worker.fetch(req(h, body), { SHOPIFY_API_SECRET: "test-secret", N8N_INGEST_URL: env.N8N_INGEST_URL });
  assert.equal(r.status, 503); assert.equal((await r.json()).error, "trusted_ingress_not_configured"); assert.equal(calls, 0);
});

test("invalid HMAC is rejected before any upstream request", async () => {
  let calls = 0; globalThis.fetch = async () => { calls++; throw Error("unexpected"); };
  const body = '{"id":1}', h = await headers(body, { "x-shopify-hmac-sha256": "invalid" });
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 401); assert.equal(calls, 0);
});

test("only trusted durable receipt endpoint receives the raw body", async () => {
  const body = '{"id":1}', h = await headers(body); let seen;
  globalThis.fetch = async (url, init) => {
    seen = { url, init, body: new TextDecoder().decode(init.body) };
    return Response.json(acceptedReceipt());
  };
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 202); assert.equal(seen.url, env.SHOPIFY_INGRESS_RECEIPT_URL);
  assert.equal(seen.body, body); assert.equal(seen.init.headers.authorization, "Bearer test-token");
  assert.equal(seen.init.headers["x-shopify-webhook-id"], "delivery-123");
  assert.equal(seen.init.headers["x-shopify-event-id"], undefined);
});

test("accepted receipt without a replay job ID is rejected", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json(acceptedReceipt({ replay_job_id: undefined }));
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503);
});

test("replay_accepted receipt with terminal job state is rejected", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json(acceptedReceipt({ status: "replay_accepted", replay_job_state: "SUCCEEDED" }));
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503);
});

test("all other live nonterminal job states are accepted", async () => {
  for (const replay_job_state of ["CLAIMED", "RUNNING", "RETRY_WAIT"]) {
    const body = '{"id":1}', h = await headers(body);
    globalThis.fetch = async () => Response.json(acceptedReceipt({ replay_job_state }));
    const r = await worker.fetch(req(h, body), env);
    assert.equal(r.status, 202, replay_job_state);
  }
});

test("unknown replay job states are rejected", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json(acceptedReceipt({ replay_job_state: "PAUSED" }));
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503);
});

test("duplicate receipt is rejected unless webhook is already PROCESSED", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json({ status: "duplicate", webhook_id: webhookId, webhook_status: "FAILED" });
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503);
});

test("duplicate receipt for PROCESSED webhook is acknowledged with 200", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json({ status: "duplicate", webhook_id: webhookId, webhook_status: "PROCESSED" });
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 200);
});

test("malformed replay job UUID is rejected", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json(acceptedReceipt({ replay_job_id: "not-a-uuid" }));
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503);
});

test("receipt must return a valid durable webhook UUID", async () => {
  const body = '{"id":1}', h = await headers(body);
  globalThis.fetch = async () => Response.json(acceptedReceipt({ webhook_id: "not-a-uuid" }));
  const r = await worker.fetch(req(h, body), env);
  assert.equal(r.status, 503); assert.equal((await r.json()).error, "trusted_ingress_did_not_acknowledge");
});
