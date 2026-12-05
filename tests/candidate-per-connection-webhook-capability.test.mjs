import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(new URL("../supabase/migrations/20261205120000_per_connection_shopify_webhook_capability.sql", import.meta.url), "utf8");
const oauth = readFileSync(new URL("../supabase/functions/henvalt-shopify-oauth/index.ts", import.meta.url), "utf8");
const edge = readFileSync(new URL("../supabase/functions/henvalt-shopify-webhook-ingress/handler.mjs", import.meta.url), "utf8");
const worker = readFileSync(new URL("../cloudflare/staging-supabase-ingress-worker.js", import.meta.url), "utf8");

test("connection capability hashes are unique, format constrained and never stored as plaintext", () => {
  assert.match(migration, /webhook_ingress_token_hash text/);
  assert.ok(migration.includes("webhook_ingress_token_hash ~ '^[0-9a-f]{64}$'"));
  assert.match(migration, /unique index[\s\S]*?webhook_ingress_token_hash_uidx/i);
  assert.match(oauth, /henvalt:shopify-webhook-ingress:v2:/);
  assert.match(oauth, /await sha256\(ingressCapability\)/);
  assert.match(oauth, /set_shopify_webhook_ingress_capability_v1/);
  assert.match(oauth, /p_token_hash: topicCapabilityHash/);
  assert.ok(migration.includes("revoke all on function henvalt.set_shopify_webhook_ingress_capability_v1"));
  assert.ok(migration.includes("grant execute on function henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)"));
  assert.match(oauth, /if \(IS_STAGING_SUPABASE\)/);
  assert.doesNotMatch(oauth, /webhook_ingress_token:\s*ingressCapability/);
});

test("OAuth registers a connection-specific webhook destination", () => {
  assert.ok(oauth.includes("henvalt:shopify-webhook-ingress:v2:${connectionId}:${spec.topic}"));
  assert.match(oauth, /p_topic: spec\.topic/);
  assert.match(oauth, /webhookUris\.get\(spec\.topic\)/);
});

test("OAuth audit records never persist the bearer capability path", () => {
  assert.match(oauth, /const auditDestination = \(\(\) =>/);
  assert.match(oauth, /CAPABILITY_REDACTED/);
  assert.match(oauth, /destination: auditDestination/);
  assert.doesNotMatch(oauth, /destination:\s*webhookUri/);
});

test("Worker accepts only the high-entropy path capability and forwards it privately", () => {
  assert.ok(worker.includes("capabilityMatch = url.pathname.match"));
  assert.ok(worker.includes("[0-9a-f]{64}"));
  assert.match(worker, /x-henvalt-ingress-capability/);
  assert.match(worker, /henvalt-shopify-webhook-ingress/);
});

test("Edge Function authenticates the worker, verifies raw Shopify HMAC and hashes the capability", () => {
  assert.match(edge, /x-henvalt-ingress-capability/);
  assert.match(edge, /verifyShopifyHmac\(raw, hmac, env\.SHOPIFY_API_SECRET\)/);
  assert.match(edge, /crypto\.subtle\.digest\([\s\S]*?ingressCapability/);
  assert.match(edge, /receive_shopify_webhook_capability_v1/);
  assert.match(edge, /p_ingress_token_hash: ingressTokenHash/);
  assert.match(edge, /p_topic: topic/);
});

test("database resolves exactly one active connection by capability and validates shop domain", () => {
  assert.match(migration, /cap\.token_hash = p_ingress_token_hash/);
  assert.match(migration, /cap\.topic = p_topic/);
  assert.match(migration, /shopify_webhook_ingress_capabilities/);
  assert.match(migration, /and lower\(sc\.shop_domain\) = v_shop_domain/);
  assert.match(migration, /and sc\.active = true/);
  assert.match(migration, /for share of sc, t/);
  assert.match(migration, /if not found or v_connection_id is null/);
  assert.match(migration, /shopify_connection_id', v_connection_id/);
  assert.ok(migration.includes("SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED"));
  assert.ok(!migration.includes("SHOPIFY_WEBHOOK_CONNECTION_NOT_UNIQUE_OR_INACTIVE"));
  assert.match(migration, /shopify-connection:' \|\| v_connection_id::text/);
  assert.match(migration, /from public, anon, authenticated/);
});
