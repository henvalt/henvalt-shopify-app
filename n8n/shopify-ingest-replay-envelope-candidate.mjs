const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SHOP = /^[a-z0-9][a-z0-9-]*\.myshopify\.com$/i;
const isRecord = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
function fail(message) { throw new TypeError(`Invalid Shopify replay envelope: ${message}`); }

/** Build trusted normalizer input from the actual claim RPC row and 3-argument lease-bound loader row. */
export function buildShopifyReplayEnvelope(claim, loaded, now = Date.now()) {
  if (!isRecord(claim) || !isRecord(loaded)) fail("claim and loaded row must be objects");
  const jobId = claim.id ?? claim.job_id;
  const workerId = claim.locked_by ?? claim.worker_id;
  const leaseId = claim.lease_id;
  if (!UUID.test(String(jobId ?? "")) || jobId !== loaded.job_id) fail("claim/load job mismatch");
  if (claim.job_type !== "process_shopify_webhook" || String(claim.status).toUpperCase() !== "CLAIMED") fail("claim is not an active Shopify replay job");
  if (typeof workerId !== "string" || !workerId.trim() || workerId.length > 200) fail("worker identity is missing or invalid");
  if (!UUID.test(String(leaseId ?? ""))) fail("lease_id must be a UUID");
  if (!UUID.test(String(claim.tenant_id ?? "")) || claim.tenant_id !== loaded.tenant_id) fail("claim/load tenant mismatch");
  if (!isRecord(claim.payload) || claim.payload.webhook_id !== loaded.webhook_id) fail("claim/load webhook identity mismatch");
  if (!UUID.test(String(loaded.webhook_id ?? "")) || !UUID.test(String(loaded.tenant_id ?? ""))) fail("webhook/tenant ID must be UUIDs");
  if (typeof loaded.source_event_id !== "string" || !loaded.source_event_id.trim()) fail("delivery ID is missing");
  if (typeof loaded.topic !== "string" || !loaded.topic.trim()) fail("topic is missing");
  if (!isRecord(loaded.payload)) fail("payload must be an object");
  if (!isRecord(loaded.metadata) || loaded.metadata.ingress_hmac_verified !== true) fail("durable ingress HMAC attestation missing");
  const shopDomain = typeof loaded.metadata.shop_domain === "string" ? loaded.metadata.shop_domain.toLowerCase() : "";
  if (!SHOP.test(shopDomain)) fail("stored shop domain is invalid");
  if (loaded.metadata.shopify_webhook_id !== loaded.source_event_id) fail("stored delivery identity mismatch");
  const expiry = Date.parse(loaded.lease_expires_at);
  const claimExpiry = Date.parse(claim.lease_expires_at);
  if (!Number.isFinite(expiry) || expiry <= now) fail("lease is expired or invalid");
  if (!Number.isFinite(claimExpiry) || claimExpiry !== expiry) fail("claim/load lease expiry missing or mismatched");
  if (typeof loaded.webhook_processed !== "boolean") fail("webhook_processed must be an explicit boolean");
  const replayContext = { job_id: jobId, worker_id: workerId.trim(), lease_id: leaseId, webhook_id: loaded.webhook_id, tenant_id: loaded.tenant_id, lease_expires_at: loaded.lease_expires_at, correlation_id: loaded.correlation_id ?? null };
  if (loaded.webhook_processed === true) {
    if (loaded.processing_status !== "PROCESSED") fail("processed marker and webhook status disagree");
    return { outcome: "already_processed", replay_context: replayContext };
  }
  if (loaded.processing_status === "PROCESSED") fail("processed status is missing its processed marker");
  if (["PROCESSING", "FAILED"].includes(String(loaded.processing_status)) === false) fail("webhook state is not replayable");
  return {
    outcome: "process",
    body: { ...loaded.payload, event_id: loaded.source_event_id },
    headers: { "x-shopify-shop-domain": shopDomain, "x-shopify-topic": loaded.topic, "x-shopify-webhook-id": loaded.source_event_id },
    query: {},
    replay_context: replayContext,
  };
}
