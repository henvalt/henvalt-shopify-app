import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(new URL("../supabase/migrations/20261205120000_per_connection_shopify_webhook_capability.sql", import.meta.url), "utf8");
const oauth = readFileSync(new URL("../supabase/functions/henvalt-shopify-oauth/index.ts", import.meta.url), "utf8");
const edge = readFileSync(new URL("../supabase/functions/henvalt-shopify-webhook-ingress/handler.mjs", import.meta.url), "utf8");
const worker = readFileSync(new URL("../cloudflare/staging-supabase-ingress-worker.js", import.meta.url), "utf8");

test("connection capability hashes are unique, format constrained and never stored as plaintext", () => {
  assert.match(migration, /token_hash text not null check/);
  assert.ok(migration.includes("unique (token_hash)"));
  assert.match(migration, /shopify_webhook_ingress_capabilities/);
  assert.match(oauth, /henvalt:shopify-webhook-ingress:v3:/);
  assert.match(oauth, /await sha256\(topicCapability\)/);
  assert.match(oauth, /set_shopify_webhook_ingress_capability_v1/);
  assert.match(oauth, /p_token_hash: topicCapabilityHash/);
  assert.ok(migration.includes("revoke all on function henvalt.set_shopify_webhook_ingress_capability_v1"));
  assert.ok(migration.includes("grant execute on function henvalt.set_shopify_webhook_ingress_capability_v1(uuid,uuid,text,text)"));
  assert.match(oauth, /if \(IS_STAGING_SUPABASE\)/);
  assert.doesNotMatch(oauth, /webhook_ingress_token:\s*ingressCapability/);
});

test("OAuth registers a connection-specific webhook destination", () => {
  assert.ok(oauth.includes("henvalt:shopify-webhook-ingress:v3:${connectionId}:${spec.topic}:${stateHash}"));
  assert.doesNotMatch(oauth, /henvalt:shopify-webhook-ingress:v2:/);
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
  assert.match(migration, /where lower\(sc\.shop_domain\) = v_shop_domain/);
  assert.match(migration, /and sc\.active = true/);
  assert.match(migration, /for share of sc, t/);
  assert.match(migration, /if not found or v_connection_id is null/);
  assert.match(migration, /shopify_connection_id', v_connection_id/);
  assert.ok(migration.includes("SHOPIFY_WEBHOOK_CONNECTION_CAPABILITY_REQUIRED"));
  assert.ok(!migration.includes("SHOPIFY_WEBHOOK_CONNECTION_NOT_UNIQUE_OR_INACTIVE"));
  assert.match(migration, /shopify-connection:' \|\| v_connection_id::text/);
  assert.match(migration, /from public, anon, authenticated/);
});


test("OAuth migrates a single existing webhook subscription atomically in place", () => {
  assert.match(oauth, /webhookSubscriptionUpdate\(id:\$id,webhookSubscription:\$input\)/);
  assert.match(oauth, /mutation UpdateWebhook/);
  assert.match(oauth, /updatedSubscription\?\.id !== sameTopic\[0\]\.id/);
  assert.match(oauth, /updatedSubscription\?\.topic !== spec\.gql/);
  assert.match(oauth, /updatedSubscription\?\.uri !== expectedUri/);
  assert.match(oauth, /duplicate_topic_subscriptions_require_manual_review/);
  assert.doesNotMatch(oauth, /existing_webhook_destination_requires_safe_rotation/);
});

test("OAuth enumerates all webhook subscription pages and fails closed on pagination anomalies", () => {
  assert.match(oauth, /webhookSubscriptions\(first:250,after:\$after\)/);
  assert.match(oauth, /pageInfo \{ hasNextPage endCursor \}/);
  assert.match(oauth, /webhook_subscription_pagination_invalid/);
  assert.match(oauth, /webhook_subscription_page_limit_exceeded/);
  assert.match(oauth, /await listWebhookSubscriptions\(\)/);
});

test("replay identity binds the exact HMAC-authenticated body to connection, topic and OAuth capability epoch", () => {
  assert.match(migration, /create table if not exists henvalt\.shopify_webhook_payload_fingerprints/);
  assert.match(migration, /payload_sha256 text not null/);
  assert.match(migration, /extensions\.digest\(v_raw_bytes, 'sha256'\)/);
  assert.match(migration, /pg_advisory_xact_lock/);
  assert.match(migration, /p_ingress_token_hash \|\| ':' \|\| v_payload_sha256/);
  assert.match(migration, /shopify-connection:' \|\| v_connection_id::text \|\| ':' \|\| p_topic \|\| ':delivery:'/);
  assert.match(migration, /delivery_identity_conflict/);
  assert.match(migration, /fp\.token_hash = p_ingress_token_hash/);
  assert.match(migration, /revoke all on table henvalt\.shopify_webhook_payload_fingerprints/);
  assert.match(oauth, /henvalt:shopify-webhook-ingress:v3:\$\{connectionId\}:\$\{spec\.topic\}:\$\{stateHash\}/);
});

test("edge handler reports delivery-ID reuse with different content as conflict", () => {
  assert.match(edge, /row\.http_status === 409/);
  assert.match(edge, /delivery_identity_conflict/);
});

test("OAuth retains old capability until every new subscription destination is verified", () => {
  const verifyIndex = oauth.indexOf("const allWebhooksRegistered=");
  const retireIndex = oauth.indexOf("retire_shopify_webhook_ingress_capabilities_v1");
  assert.ok(verifyIndex >= 0 && retireIndex > verifyIndex);
  assert.match(oauth, /if \(IS_STAGING_SUPABASE && allWebhooksRegistered\)/);
  assert.match(migration, /primary key \(shopify_connection_id, topic, token_hash\)/);
  assert.match(migration, /on conflict do nothing/);
  assert.match(migration, /delete from henvalt\.shopify_webhook_ingress_capabilities cap/);
  assert.match(migration, /grant execute on function henvalt\.retire_shopify_webhook_ingress_capabilities_v1/);
});

test("payload fingerprint rows contain hashes and are bound to one connection/topic/capability epoch", () => {
  assert.match(migration, /primary key \(shopify_connection_id, topic, token_hash, payload_sha256\)/);
  assert.match(migration, /webhook_event_id uuid not null references henvalt\.webhook_events/);
  assert.match(migration, /pg_advisory_xact_lock/);
  assert.match(migration, /extensions\.digest\(v_raw_bytes, 'sha256'\)/);
});
