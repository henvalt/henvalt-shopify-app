export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === "GET" && (url.pathname === "/" || url.pathname === "/health")) {
      const configured = Boolean(
        env.SHOPIFY_API_SECRET &&
        env.SHOPIFY_INGRESS_RECEIPT_URL &&
        env.SHOPIFY_INGRESS_RECEIPT_TOKEN
      );
      return Response.json(
        { service: "henvalt-shopify-trusted-ingress-candidate", configured },
        { headers: { "cache-control": "no-store" } }
      );
    }

    if (request.method === "OPTIONS") return new Response(null, { status: 204 });
    if (request.method !== "POST" || url.pathname !== "/shopify/webhooks") {
      return Response.json({ error: "not_found" }, { status: 404 });
    }

    // The delivery ID is the Shopify delivery identity. Event ID is not a fallback.
    const shop = (request.headers.get("x-shopify-shop-domain") || "").trim().toLowerCase();
    const topic = (request.headers.get("x-shopify-topic") || "").trim().toLowerCase();
    const hmac = (request.headers.get("x-shopify-hmac-sha256") || "").trim();
    const webhookId = (request.headers.get("x-shopify-webhook-id") || "").trim();

    if (
      !/^[a-z0-9][a-z0-9-]*\.myshopify\.com$/.test(shop) ||
      !/^[a-z0-9_]+\/[a-z0-9_]+$/.test(topic) ||
      !hmac ||
      !webhookId
    ) {
      return Response.json({ error: "invalid_webhook_headers" }, { status: 400 });
    }

    if (
      !env.SHOPIFY_API_SECRET ||
      !env.SHOPIFY_INGRESS_RECEIPT_URL ||
      !env.SHOPIFY_INGRESS_RECEIPT_TOKEN
    ) {
      // Never fall back to the legacy n8n URL: it does not prove connection ownership.
      return Response.json({ error: "trusted_ingress_not_configured" }, { status: 503 });
    }

    let raw;
    try {
      raw = await request.arrayBuffer();
    } catch {
      return Response.json({ error: "invalid_request_body" }, { status: 400 });
    }
    if (raw.byteLength === 0) return Response.json({ error: "empty_request_body" }, { status: 400 });
    if (raw.byteLength > 1_000_000) return Response.json({ error: "body_too_large" }, { status: 413 });

    let expected;
    try {
      const key = await crypto.subtle.importKey(
        "raw",
        new TextEncoder().encode(env.SHOPIFY_API_SECRET),
        { name: "HMAC", hash: "SHA-256" },
        false,
        ["sign"]
      );
      const signature = new Uint8Array(await crypto.subtle.sign("HMAC", key, raw));
      expected = btoa(String.fromCharCode(...signature));
    } catch {
      return Response.json({ error: "hmac_verification_unavailable" }, { status: 503 });
    }

    if (!constantTimeEqual(expected, hmac)) {
      return Response.json({ error: "invalid_hmac" }, { status: 401 });
    }

    // This endpoint must verify the exact active shop connection and persist the
    // webhook receipt + replay job atomically. It must not accept caller tenant IDs.
    let receipt;
    try {
      receipt = await fetch(env.SHOPIFY_INGRESS_RECEIPT_URL, {
        method: "POST",
        headers: {
          "authorization": `Bearer ${env.SHOPIFY_INGRESS_RECEIPT_TOKEN}`,
          "content-type": "application/octet-stream",
          "x-shopify-shop-domain": shop,
          "x-shopify-topic": topic,
          "x-shopify-hmac-sha256": hmac,
          "x-shopify-webhook-id": webhookId,
          "x-shopify-api-version": request.headers.get("x-shopify-api-version") || ""
        },
        body: raw
      });
    } catch {
      return Response.json({ error: "trusted_ingress_unavailable" }, { status: 503 });
    }

    if (!receipt.ok) {
      return Response.json({ error: "trusted_ingress_rejected" }, { status: 503 });
    }

    let result;
    try {
      result = await receipt.json();
    } catch {
      return Response.json({ error: "invalid_trusted_ingress_response" }, { status: 503 });
    }

    const isUuid = (value) =>
      typeof value === "string" &&
      /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
    // These are the live henvalt.job_status enum's nonterminal values.
    const activeJobStates = new Set(["QUEUED", "CLAIMED", "RUNNING", "RETRY_WAIT"]);
    const validWebhookId = isUuid(result?.webhook_id);
    const acceptedOrReplay =
      ["accepted", "replay_accepted"].includes(result?.status) &&
      validWebhookId &&
      isUuid(result?.replay_job_id) &&
      activeJobStates.has(result?.replay_job_state);
    const processedDuplicate =
      result?.status === "duplicate" &&
      validWebhookId &&
      result?.webhook_status === "PROCESSED";

    if (!acceptedOrReplay && !processedDuplicate) {
      return Response.json({ error: "trusted_ingress_did_not_acknowledge" }, { status: 503 });
    }

    return Response.json(
      { status: result.status, webhook_id: result.webhook_id },
      { status: processedDuplicate ? 200 : 202, headers: { "cache-control": "no-store" } }
    );
  }
};

function constantTimeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
