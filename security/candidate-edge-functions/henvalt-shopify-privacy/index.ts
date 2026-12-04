import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const SHOPIFY_API_SECRET = Deno.env.get("SHOPIFY_API_SECRET") ?? "";

function json(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function verifyHmac(raw: string, supplied: string): Promise<boolean> {
  if (!SHOPIFY_API_SECRET || !supplied) return false;
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(SHOPIFY_API_SECRET),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const signature = new Uint8Array(await crypto.subtle.sign(
    "HMAC", key, new TextEncoder().encode(raw),
  ));
  const expected = btoa(String.fromCharCode(...signature));
  return safeEqual(expected, supplied);
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function db(path: string, init: RequestInit = {}) {
  return fetch(SUPABASE_URL + path, {
    ...init,
    headers: {
      apikey: SERVICE_ROLE_KEY,
      authorization: "Bearer " + SERVICE_ROLE_KEY,
      "content-type": "application/json",
      "accept-profile": "henvalt",
      "content-profile": "henvalt",
      ...(init.headers ?? {}),
    },
  });
}

/**
 * Candidate replacement for the production handler.
 *
 * It only verifies and persists the compliance receipt. It deliberately does
 * not export or redact customer/shop data in the webhook request. The queue
 * worker and leased SQL wrappers own that lifecycle. Until connection-scoped
 * export/redaction is implemented, those wrappers must return REVIEW_REQUIRED.
 *
 * Requires the connection-scoped privacy receipt/lease migrations to be applied
 * in an isolated environment first. This file is not deployed by this PR.
 */
Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY || !SHOPIFY_API_SECRET) {
    return json(503, { error: "privacy_handler_not_configured" });
  }

  const topic = (req.headers.get("x-shopify-topic") ?? "").toLowerCase();
  const shop = (req.headers.get("x-shopify-shop-domain") ?? "").toLowerCase();
  const webhookId = req.headers.get("x-shopify-webhook-id") ?? "";
  const hmac = req.headers.get("x-shopify-hmac-sha256") ?? "";

  if (!["customers/data_request", "customers/redact", "shop/redact"].includes(topic) ||
      !/^[a-z0-9][a-z0-9-]*\.myshopify\.com$/.test(shop) ||
      !shopId || !webhookId || webhookId.length > 128 || !hmac) {
    return json(400, { error: "invalid_compliance_webhook_headers" });
  }

  const raw = await req.text();
  if (raw.length > 1_000_000) return json(413, { error: "payload_too_large" });
  if (!(await verifyHmac(raw, hmac))) return json(401, { error: "invalid_hmac" });

  let payload: Record<string, unknown>;
  try {
    payload = JSON.parse(raw);
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
      return json(400, { error: "invalid_json_object" });
    }
  } catch {
    return json(400, { error: "invalid_json" });
  }

  if (payload.shop_domain &&
      String(payload.shop_domain).toLowerCase() !== shop) {
    return json(400, { error: "shop_domain_mismatch" });
  }
  // The shop ID must come from the HMAC-covered body. The corresponding
  // X-Shopify-Shop-Id header is not signed and is deliberately ignored.
  const signedShopId = payload.shop_id == null ? "" : String(payload.shop_id).trim();
  if (!signedShopId || signedShopId.length > 128) {
    return json(400, { error: "signed_shop_id_missing" });
  }
  const customer = payload.customer && typeof payload.customer === "object"
    ? payload.customer as Record<string, unknown> : undefined;
  const dataRequest = payload.data_request && typeof payload.data_request === "object"
    ? payload.data_request as Record<string, unknown> : undefined;
  const customerId = customer?.id == null ? null : String(customer.id);
  const rawEmail = typeof customer?.email === "string" ? customer.email.trim() : null;
  if (rawEmail && rawEmail.length > 320) return json(400, { error: "customer_email_too_long" });
  const minimalPayload = {
    shop_id: signedShopId,
    customer_email: rawEmail ? rawEmail.toLowerCase() : null,
  };

  // Resolve the tenant only from the exact signed shop domain + Shopify shop ID.
  // An unmatched or inactive shop is still durably receipted as REVIEW_REQUIRED.
  const connection = await db(
    "/rest/v1/shopify_connections?select=tenant_id&shop_domain=eq." +
      encodeURIComponent(shop) + "&shopify_shop_id=eq." +
      encodeURIComponent(signedShopId) + "&active=eq.true&limit=2",
  );
  if (!connection.ok) return json(503, { error: "shop_connection_lookup_failed" });
  const connections = await connection.json().catch(() => []);
  const tenantId = Array.isArray(connections) && connections.length === 1
    ? connections[0]?.tenant_id ?? null
    : null;

  const digest = new Uint8Array(await crypto.subtle.digest(
    "SHA-256", new TextEncoder().encode(raw),
  ));
  const signedPayloadHash = hex(digest);

  // The SQL RPC independently resolves and validates domain + shop ID + tenant.
  // It stores unmatched requests without tenant scope for manual review.
  const customer = payload.customer && typeof payload.customer === "object"
    ? payload.customer as Record<string, unknown> : undefined;
  const dataRequest = payload.data_request && typeof payload.data_request === "object"
    ? payload.data_request as Record<string, unknown> : undefined;

  const persisted = await db("/rest/v1/rpc/persist_shopify_privacy_request", {
    method: "POST",
    body: JSON.stringify({
      p_tenant_id: tenantId,
      p_shop_domain: shop,
      p_shopify_shop_id: signedShopId,
      p_topic: topic,
      p_webhook_id: webhookId,
      p_signed_payload_hash: signedPayloadHash,
      p_customer_id: customer?.id == null ? null : String(customer.id),
      p_request_id: dataRequest?.id == null ? null : String(dataRequest.id),
      p_payload: payload,
      p_status: "PENDING",
    }),
  });
  if (!persisted.ok) return json(503, { error: "privacy_request_persistence_failed" });

  const receipts = await persisted.json().catch(() => []);
  const receipt = Array.isArray(receipts) ? receipts[0] : null;
  if (!receipt?.id) return json(503, { error: "privacy_request_receipt_missing" });

  // No inline export, redaction, or tenant deletion. The leased queue worker
  // determines completion; unsafe or unimplemented work remains review-required.
  return json(200, {
    received: true,
    queued: true,
    topic,
    status: receipt.status,
    review_required: receipt.status === "REVIEW_REQUIRED",
  });
});
