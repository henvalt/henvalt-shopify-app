declare const Deno: {
  env: { get(name: string): string | undefined };
  serve(handler: (request: Request) => Response | Promise<Response>): void;
};

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const SHOPIFY_API_SECRET = Deno.env.get("SHOPIFY_API_SECRET") ?? "";

type Json = Record<string, unknown>;

function json(status: number, body: Json) {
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
function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}
async function readBoundedBody(req: Request, maxBytes: number): Promise<Uint8Array | null> {
  if (!req.body) return new Uint8Array();
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel();
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const result = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return result;
}
async function verifyHmac(raw: Uint8Array, supplied: string): Promise<boolean> {
  if (!SHOPIFY_API_SECRET || !supplied) return false;
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(SHOPIFY_API_SECRET),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const signature = new Uint8Array(await crypto.subtle.sign(
    "HMAC", key, toArrayBuffer(raw),
  ));
  return safeEqual(btoa(String.fromCharCode(...signature)), supplied);
}
function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}
async function db(path: string, init: RequestInit = {}) {
  try {
    return await fetch(SUPABASE_URL + path, {
      ...init,
      signal: init.signal ?? AbortSignal.timeout(1800),
      headers: {
      apikey: SERVICE_ROLE_KEY,
      authorization: "Bearer " + SERVICE_ROLE_KEY,
      "content-type": "application/json",
      "accept-profile": "henvalt",
      "content-profile": "henvalt",
        ...(init.headers ?? {}),
      },
    });
  } catch {
    return new Response(JSON.stringify({ error: "database_unavailable" }), {
      status: 503,
      headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
    });
  }
}

/**
 * Candidate replacement only. This handler verifies and durably receipts
 * Shopify privacy webhooks; it never performs export, redaction, or deletion.
 * The Shopify shop ID is read only from the HMAC-covered body, never from the
 * unsigned X-Shopify-Shop-Id header. Unmatched requests are persisted for review.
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
      !/^[a-z0-9][a-z0-9-]*\\.myshopify\\.com$/.test(shop) ||
      !/^[a-zA-Z0-9_-]{1,128}$/.test(webhookId) || !hmac) {
    return json(400, { error: "invalid_compliance_webhook_headers" });
  }

  let raw: Uint8Array | null;
  try {
    raw = await readBoundedBody(req, 1_000_000);
  } catch {
    return json(503, { error: "request_body_read_failed" });
  }
  if (!raw) return json(413, { error: "payload_too_large" });
  if (!(await verifyHmac(raw, hmac))) return json(401, { error: "invalid_hmac" });

  let payload: Json;
  try {
    const parsed: unknown = JSON.parse(new TextDecoder().decode(raw));
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return json(400, { error: "invalid_json_object" });
    }
    payload = parsed as Json;
  } catch {
    return json(400, { error: "invalid_json" });
  }

  if (payload.shop_domain &&
      String(payload.shop_domain).toLowerCase() !== shop) {
    return json(400, { error: "signed_shop_domain_mismatch" });
  }

  // Shopify shop ID is part of the signed body. Never trust the unsigned header.
  const signedShopId = payload.shop_id == null ? "" : String(payload.shop_id).trim();
  if (!signedShopId || signedShopId.length > 128) {
    return json(400, { error: "signed_shop_id_missing" });
  }

  const customer = payload.customer && typeof payload.customer === "object"
    ? payload.customer as Json : undefined;
  const dataRequest = payload.data_request && typeof payload.data_request === "object"
    ? payload.data_request as Json : undefined;
  const customerId = customer?.id == null ? null : String(customer.id);
  const rawEmail = typeof customer?.email === "string" ? customer.email.trim() : null;
  if (rawEmail && rawEmail.length > 320) return json(400, { error: "customer_email_too_long" });
  if (topic !== "shop/redact" && !customerId && !rawEmail) {
    return json(400, { error: "customer_identifier_missing" });
  }

  // Store only the minimum identifier payload required for review/processing.
  const minimalPayload = {
    shop_id: signedShopId,
    customer_email: rawEmail ? rawEmail.toLowerCase() : null,
  };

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
    "SHA-256", toArrayBuffer(raw),
  ));
  const signedPayloadHash = hex(digest);

  const persisted = await db("/rest/v1/rpc/persist_shopify_privacy_request", {
    method: "POST",
    body: JSON.stringify({
      p_tenant_id: tenantId,
      p_shop_domain: shop,
      p_shopify_shop_id: signedShopId,
      p_topic: topic,
      p_webhook_id: webhookId,
      p_signed_payload_hash: signedPayloadHash,
      p_customer_id: customerId,
      p_request_id: dataRequest?.id == null ? null : String(dataRequest.id),
      p_payload: minimalPayload,
      p_status: "PENDING",
    }),
  });
  if (!persisted.ok) return json(503, { error: "privacy_request_persistence_failed" });

  const receipts = await persisted.json().catch(() => []);
  const receipt = Array.isArray(receipts) ? receipts[0] : null;
  if (!receipt?.id) return json(503, { error: "privacy_request_receipt_missing" });

  // Processing is delegated to the leased queue worker. Until exact-connection
  // export/redaction exists, it must finish as REVIEW_REQUIRED, never tenant-wide.
  return json(200, {
    received: true,
    queued: true,
    topic,
    status: receipt.status,
    review_required: receipt.status === "REVIEW_REQUIRED",
  });
});
