import { Client } from "pg";

const MAX_BODY_BYTES = 150_000;
const MAX_CLOCK_SKEW_SECONDS = 60;
const PROVIDER_TIMEOUT_MS = 8_000;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function response(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function constantTimeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function hex(bytes) {
  return [...new Uint8Array(bytes)].map((v) => v.toString(16).padStart(2, "0")).join("");
}

async function verifyRequest(request, rawBody, secret, nowSeconds) {
  const timestamp = request.headers.get("x-henvalt-egress-timestamp") || "";
  const signature = request.headers.get("x-henvalt-egress-signature") || "";
  if (!/^\d{10}$/.test(timestamp) || Math.abs(nowSeconds - Number(timestamp)) > MAX_CLOCK_SKEW_SECONDS) return false;
  if (!/^[a-f0-9]{64}$/i.test(signature)) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(timestamp + "." + rawBody));
  return constantTimeEqual(hex(digest), signature.toLowerCase());
}

function validMessage(message, recipient) {
  if (!message || typeof message !== "object") return false;
  const from = message.from?.email;
  if (!Array.isArray(message.to) || message.to.length !== 1) return false;
  if (message.cc !== undefined && (!Array.isArray(message.cc) || message.cc.length > 0)) return false;
  if (message.bcc !== undefined && (!Array.isArray(message.bcc) || message.bcc.length > 0)) return false;
  const to = message.to[0]?.email;
  return typeof from === "string" && EMAIL_RE.test(from) &&
    typeof to === "string" && EMAIL_RE.test(to) &&
    to.trim().toLowerCase() === recipient &&
    typeof message.subject === "string" && message.subject.length > 0 && message.subject.length <= 200 &&
    (typeof message.html === "string" || typeof message.text === "string");
}

function validIdentity(body) {
  return body && (body.mode === "legacy" || body.mode === "v2") &&
    UUID_RE.test(body.tenant_id || "") && UUID_RE.test(body.delivery_request_id || "");
}

export function createMailerSendEgressHandler({ ClientImpl = Client, fetchImpl = fetch, now = () => Date.now() }) {
  return async (request, env) => {
    if (request.method !== "POST") return response(405, { error: "method_not_allowed" });
    if (!env?.DATABASE_URL || !env?.EGRESS_PROXY_SECRET) return response(503, { error: "egress_service_not_configured" });

    let url;
    try { url = new URL(env.DATABASE_URL); } catch {
      return response(503, { error: "invalid_session_database_url" });
    }
    // Port 5432 is Supabase direct/session mode. Transaction pooling (6543) cannot
    // preserve the session-level advisory lock across the provider HTTP request.
    if (url.port !== "5432" || !url.hostname) return response(503, { error: "session_database_connection_required" });
    // node-postgres lets SSL query parameters override the explicit ssl option.
    // Strip them so production always uses the platform trust store and verifies
    // the server certificate.
    for (const key of ["sslmode", "sslrootcert", "sslcert", "sslkey", "sslpassword"]) {
      url.searchParams.delete(key);
    }

    const declaredLength = Number(request.headers.get("content-length") || "0");
    if (Number.isFinite(declaredLength) && declaredLength > MAX_BODY_BYTES) return response(413, { error: "request_too_large" });
    let rawBody = await request.text();
    if (new TextEncoder().encode(rawBody).byteLength > MAX_BODY_BYTES) return response(413, { error: "request_too_large" });
    if (!await verifyRequest(request, rawBody, env.EGRESS_PROXY_SECRET, Math.floor(now() / 1000))) {
      return response(401, { error: "invalid_egress_signature" });
    }

    let body;
    try { body = JSON.parse(rawBody); } catch { return response(400, { error: "invalid_json" }); }
    rawBody = "";
    if (!validIdentity(body)) return response(400, { error: "invalid_delivery_identity" });
    if (!body.message || typeof body.message !== "object") return response(400, { error: "invalid_message" });
    if (body.mode === "v2" && (!UUID_RE.test(body.attempt_id || "") ||
        !/^[a-f0-9]{64}$/i.test(body.claim_token || "") ||
        !Number.isSafeInteger(Number(body.fence_epoch)) || Number(body.fence_epoch) < 1 ||
        typeof body.provider_token !== "string" || body.provider_token.length < 20 || body.provider_token.length > 512)) {
      return response(400, { error: "invalid_v2_fence_identity" });
    }

    const client = new ClientImpl({
      connectionString: url.toString(),
      ssl: env.RUNTIME_ENV === "test" && env.DATABASE_SSL === "disable"
        ? false
        : {
            rejectUnauthorized: true,
            ...(env.DATABASE_CA_CERT ? { ca: env.DATABASE_CA_CERT } : {}),
          },
      connectionTimeoutMillis: 5_000,
      statement_timeout: 5_000,
      application_name: "henvalt-mailersend-egress-session-lock",
    });
    let lockedCustomer = false;
    let lockedIdentity = false;
    let customerLockKey = "";
    let identityLockKey = "";
    let transactionOpen = false;
    let providerToken = "";
    try {
      await client.connect();
      const identityResult = await client.query(
        "SELECT * FROM henvalt_egress.get_mailersend_delivery_recipient_for_egress($1::uuid, $2::uuid)",
        [body.tenant_id, body.delivery_request_id],
      );
      const initialIdentity = identityResult.rows?.[0];
      const recipient = initialIdentity?.recipient;
      const customerId = initialIdentity?.customer_id;
      const customerEmail = initialIdentity?.customer_email;
      if (
        typeof recipient !== "string" || !EMAIL_RE.test(recipient) ||
        typeof customerEmail !== "string" || customerEmail !== recipient ||
        typeof customerId !== "string" || !UUID_RE.test(customerId) ||
        !validMessage(body.message, recipient)
      ) {
        return response(409, { error: "delivery_identity_or_message_mismatch", stage: "pre_provider" });
      }

      customerLockKey = "henvalt:customer-communication-customer:" + body.tenant_id.toLowerCase() + ":" + customerId.toLowerCase();
      identityLockKey = "henvalt:customer-communication:" + body.tenant_id.toLowerCase() + ":" + recipient;
      await client.query("BEGIN");
      transactionOpen = true;
      // Global lock order: customer identity first, then normalized email.
      await client.query("SELECT pg_advisory_lock(hashtextextended($1, 0))", [customerLockKey]);
      lockedCustomer = true;
      await client.query("SELECT pg_advisory_lock(hashtextextended($1, 0))", [identityLockKey]);
      lockedIdentity = true;

      // Re-read both identities under both locks. A customer email change or
      // delivery-request reassignment before lock acquisition must fail closed.
      const lockedIdentityResult = await client.query(
        "SELECT * FROM henvalt_egress.get_mailersend_delivery_recipient_for_egress($1::uuid, $2::uuid)",
        [body.tenant_id, body.delivery_request_id],
      );
      const lockedRow = lockedIdentityResult.rows?.[0];
      if (
        lockedRow?.recipient !== recipient ||
        lockedRow?.customer_id !== customerId ||
        lockedRow?.customer_email !== customerEmail
      ) {
        return response(409, { error: "delivery_recipient_changed_before_egress", stage: "pre_provider" });
      }

      if (body.mode === "legacy") {
        const tokenResult = await client.query(
          "SELECT henvalt_egress.get_mailersend_token_for_delivery($1::uuid, $2::uuid) AS provider_token",
          [body.tenant_id, body.delivery_request_id],
        );
        providerToken = tokenResult.rows?.[0]?.provider_token || "";
      } else {
        providerToken = body.provider_token;
        body.provider_token = "";
        const fence = await client.query(
          "SELECT henvalt_egress.begin_mailersend_delivery_egress_v2($1::uuid,$2::uuid,$3::uuid,$4::text,$5::bigint,$6::uuid,$7::text,$8::integer) AS allowed",
          [
            body.tenant_id, body.delivery_request_id, body.attempt_id, body.claim_token,
            Number(body.fence_epoch), body.retry_job_id || null, body.retry_worker_id || null,
            body.generation_number == null ? null : Number(body.generation_number),
          ],
        );
        if (fence.rows?.[0]?.allowed !== true) return response(409, { error: "provider_egress_fence_rejected", stage: "pre_provider" });
      }

      if (typeof providerToken !== "string" || providerToken.length < 20 || providerToken.length > 512) {
        return response(409, { error: "tenant_provider_credential_unavailable", stage: "pre_provider" });
      }

      // Commit authorization before the external HTTP call, while preserving
      // the session-level advisory lock on this same PostgreSQL connection.
      await client.query("COMMIT");
      transactionOpen = false;

      let providerResponse;
      try {
        providerResponse = await fetchImpl("https://api.mailersend.com/v1/email", {
          method: "POST",
          redirect: "error",
          signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
          headers: {
            authorization: "Bearer " + providerToken,
            "content-type": "application/json",
            "x-requested-with": "XMLHttpRequest",
          },
          body: JSON.stringify(body.message),
        });
      } catch {
        // Never retry this attempt automatically: the provider may have accepted it.
        return response(502, { error: "provider_transport_ambiguous", stage: "provider_egress" });
      }
      const raw = await providerResponse.text().catch(() => "");
      let providerBody = {};
      if (raw) {
        try { providerBody = JSON.parse(raw); } catch { providerBody = { message: raw.slice(0, 1000) }; }
      }
      const messageId = providerResponse.headers.get("x-message-id");
      return response(providerResponse.status, {
        ...(providerBody && typeof providerBody === "object" ? providerBody : { result: providerBody }),
        ...(messageId ? { provider_message_id: messageId } : {}),
        stage: "provider_egress",
      });
    } catch (error) {
      return response(503, {
        error: "egress_database_or_authorization_failed",
        stage: "pre_provider",
        ...(env.RUNTIME_ENV === "test" ? { diagnostic: String(error?.message || error).slice(0, 200) } : {}),
      });
    } finally {
      providerToken = "";
      if (transactionOpen) {
        try { await client.query("ROLLBACK"); } catch { /* Closing the session releases transaction and session locks. */ }
      }
      if (lockedIdentity && identityLockKey) {
        try { await client.query("SELECT pg_advisory_unlock(hashtextextended($1, 0))", [identityLockKey]); }
        catch { /* Closing the session releases every session-level advisory lock. */ }
      }
      if (lockedCustomer && customerLockKey) {
        try { await client.query("SELECT pg_advisory_unlock(hashtextextended($1, 0))", [customerLockKey]); }
        catch { /* Closing the session releases every session-level advisory lock. */ }
      }
      try { await client.end(); } catch { /* Closing the socket is the final lock-release guarantee. */ }
    }
  };
}

export default {
  async fetch(request, env) {
    return createMailerSendEgressHandler()(request, env);
  },
};
