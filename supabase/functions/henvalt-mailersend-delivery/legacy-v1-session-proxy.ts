import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

const json = (status: number, body: Record<string, unknown>, extra: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      ...extra,
    },
  });

function constantTimeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

function validEmail(value: unknown): value is string {
  return typeof value === "string" &&
    value.length <= 254 &&
    /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
}

function isUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
}

async function signEgressProxyRequest(secret: string, timestamp: string, rawBody: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const digest = await crypto.subtle.sign(
    "HMAC",
    key,
    new TextEncoder().encode(timestamp + "." + rawBody),
  );
  return [...new Uint8Array(digest)].map((value) => value.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "access-control-allow-origin": "*",
        "access-control-allow-headers": "authorization, apikey, content-type",
        "access-control-allow-methods": "POST, OPTIONS",
        "cache-control": "no-store",
      },
    });
  }

  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) return json(503, { error: "delivery_service_not_configured" });

  const authorization = req.headers.get("authorization") ?? "";
  const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
  if (!constantTimeEqual(bearer, SERVICE_ROLE_KEY)) {
    return json(401, { error: "service_role_required" });
  }

  let apiToken = "";
  try {
    const body = await req.json().catch(() => ({}));

    const tenantId = body.tenant_id;
    const deliveryRequestId = body.delivery_request_id;
    const recipient = body.to;
    const sender = body.from_email;
    const fromName = body.from_name;
    const subject = body.subject;
    const html = body.html_body;
    const textBody = body.text_body;
    const replyTo = body.reply_to;

    if (!isUuid(tenantId) || !isUuid(deliveryRequestId)) {
      return json(400, { error: "invalid_delivery_identity" });
    }
    if (!validEmail(recipient) || !validEmail(sender) ||
        (replyTo != null && replyTo !== "" && !validEmail(replyTo))) {
      return json(400, { error: "invalid_email_address" });
    }
    if (typeof fromName !== "string" || fromName.trim().length < 1 || fromName.length > 120 ||
        typeof subject !== "string" || subject.trim().length < 1 || subject.length > 200) {
      return json(400, { error: "invalid_message_headers" });
    }
    if ((typeof html !== "string" || html.length < 1 || html.length > 100000) &&
        (typeof textBody !== "string" || textBody.length < 1 || textBody.length > 20000)) {
      return json(400, { error: "message_content_required" });
    }

    const egressProxyUrl = Deno.env.get("MAILERSEND_EGRESS_PROXY_URL") ?? "";
    const egressProxySecret = Deno.env.get("MAILERSEND_EGRESS_PROXY_SECRET") ?? "";
    if (!egressProxyUrl || !egressProxySecret) {
      return json(503, { error: "session_locked_egress_proxy_not_configured" });
    }

    const message: Record<string, unknown> = {
      from: { email: sender, name: fromName },
      to: [{ email: recipient }],
      reply_to: { email: validEmail(replyTo) ? replyTo : sender },
      subject,
      tags: [
        "tenant:" + tenantId,
        "delivery:" + deliveryRequestId,
        ...(isUuid(body.intervention_id) ? ["intervention:" + body.intervention_id] : []),
        ...(isUuid(body.correlation_id) ? ["correlation:" + body.correlation_id] : []),
      ],
    };
    if (typeof html === "string" && html.length > 0) message.html = html;
    if (typeof textBody === "string" && textBody.length > 0) message.text = textBody;

    const proxyPayload = {
      mode: "legacy",
      tenant_id: tenantId,
      delivery_request_id: deliveryRequestId,
      message,
    };
    const proxyRawBody = JSON.stringify(proxyPayload);
    const proxyTimestamp = String(Math.floor(Date.now() / 1000));
    const proxySignature = await signEgressProxyRequest(egressProxySecret, proxyTimestamp, proxyRawBody);

    let providerResponse: Response;
    try {
      providerResponse = await fetch(egressProxyUrl, {
        method: "POST",
        redirect: "error",
        signal: AbortSignal.timeout(12000),
        headers: {
          "content-type": "application/json",
          "x-henvalt-egress-timestamp": proxyTimestamp,
          "x-henvalt-egress-signature": proxySignature,
        },
        body: proxyRawBody,
      });
    } catch {
      return json(502, { error: "provider_transport_ambiguous", henvalt_delivery_stage: "provider_egress" });
    }

    const proxyRaw = await providerResponse.text().catch(() => "");
    let proxyBody: unknown = null;
    try { proxyBody = JSON.parse(proxyRaw); } catch { /* ambiguous proxy response */ }
    if (!proxyBody || typeof proxyBody !== "object") {
      return json(502, { error: "egress_proxy_response_ambiguous", henvalt_delivery_stage: "provider_egress" });
    }
    const proxyResult = proxyBody as Record<string, unknown>;
    const responseHeaders: Record<string, string> = {};
    if (typeof proxyResult.provider_message_id === "string") {
      responseHeaders["x-message-id"] = proxyResult.provider_message_id;
    }
    return json(providerResponse.status, {
      ...proxyResult,
      henvalt_delivery_stage: proxyResult.stage === "provider_egress" ? "provider_egress" : "pre_provider",
    }, responseHeaders);

    const raw = await providerResponse.text().catch(() => "");
    let providerBody: unknown = {};
    if (raw) {
      try {
        providerBody = JSON.parse(raw);
      } catch {
        providerBody = { message: raw.slice(0, 1000) };
      }
    }

    const responseHeaders: Record<string, string> = {};
    const messageId = providerResponse.headers.get("x-message-id");
    if (messageId) responseHeaders["x-message-id"] = messageId;

    return json(providerResponse.status, providerBody && typeof providerBody === "object"
      ? providerBody as Record<string, unknown>
      : { result: providerBody }, responseHeaders);
  } catch {
    return json(500, { error: "delivery_provider_failed" });
  } finally {
    // Do not return, log, or persist the decrypted tenant credential.
    apiToken = "";
  }
});
