const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SHOP = /^[a-z0-9][a-z0-9-]*\.myshopify\.com$/i;
const isRecord = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
function fail(message) { throw new TypeError(`Invalid Shopify replay envelope: ${message}`); }

/** Build trusted normalizer input from the 3-argument lease-bound DB loader result. */
export function buildShopifyReplayEnvelope(claim, loaded, now = Date.now()) {
  if (!isRecord(claim) || !isRecord(loaded)) fail("claim and loaded row must be objects");
  if (!UUID.test(String(claim.job_id ?? "")) || claim.job_id !== loaded.job_id) fail("claim/load job mismatch");
  const workerId = typeof claim.worker_id === "string" ? claim.worker_id.trim() : "";
  if (!workerId || workerId.length > 200) fail("worker_id is missing or invalid");
  if (!UUID.test(String(claim.lease_id ?? ""))) fail("lease_id must be a UUID");
  if (!UUID.test(String(loaded.webhook_id ?? "")) || !UUID.test(String(loaded.tenant_id ?? ""))) fail("webhook/tenant ID must be UUIDs");
  if (typeof loaded.source_event_id !== "string" || !loaded.source_event_id.trim()) fail("delivery ID is missing");
  if (typeof loaded.topic !== "string" || !loaded.topic.trim()) fail("topic is missing");
  if (!isRecord(loaded.payload)) fail("payload must be an object");
  if (!isRecord(loaded.metadata) || loaded.metadata.ingress_hmac_verified !== true) fail("durable ingress HMAC attestation missing");
  const shopDomain = typeof loaded.metadata.shop_domain === "string" ? loaded.metadata.shop_domain.toLowerCase() : "";
  if (!SHOP.test(shopDomain)) fail("stored shop domain is not a *.myshopify.com domain");
  if (loaded.metadata.shopify_webhook_id !== loaded.source_event_id) fail("stored delivery identity mismatch");
  const expiry = Date.parse(loaded.lease_expires_at);
  if (!Number.isFinite(expiry) || expiry <= now) fail("lease is expired or invalid");
  if (!["PROCESSING", "FAILED"].includes(String(loaded.processing_status))) fail("webhook state is not replayable");
  if (loaded.webhook_processed === true) fail("webhook is already processed");
  return {
    body: { ...loaded.payload, event_id: loaded.source_event_id },
    headers: { "x-shopify-shop-domain": shopDomain, "x-shopify-topic": loaded.topic, "x-shopify-webhook-id": loaded.source_event_id },
    query: {},
    replay_context: { job_id: claim.job_id, worker_id: workerId, lease_id: claim.lease_id, webhook_id: loaded.webhook_id, tenant_id: loaded.tenant_id, lease_expires_at: loaded.lease_expires_at },
  };
}
