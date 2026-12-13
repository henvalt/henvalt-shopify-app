export function isSecureSessionPoolerUrl(value) {
  try {
    const parsed = new URL(value);
    return parsed.hostname.endsWith(".pooler.supabase.com") &&
      parsed.port === "5432" &&
      parsed.searchParams.get("sslmode") === "require";
  } catch {
    return false;
  }
}

const json = (status, body, extra = {}) => new Response(JSON.stringify(body), {
  status,
  headers: {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    ...extra,
  },
});

function constantTimeEqual(a, b) {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

function isUuid(value) {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
}

function validEmail(value) {
  return typeof value === "string" &&
    value.length <= 254 &&
    /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
}

const normalizeEmail = (value) => typeof value === "string" ? value.trim().toLowerCase() : "";

const RECIPIENT_SQL = `
  SELECT lower(NULLIF(btrim(COALESCE(dr.recipient_reference, '')), '')) AS recipient
    FROM henvalt.delivery_requests dr
   WHERE dr.id = $1::uuid
     AND dr.tenant_id = $2::uuid
     AND dr.status = 'UNKNOWN'
     AND dr.channel = 'EMAIL'
     AND lower(COALESCE(dr.provider, '')) = 'mailersend'
   LIMIT 1
`;

const ENVELOPE_ASSERTION_SQL = `
  SELECT henvalt.assert_mailersend_delivery_envelope(
    $1::uuid,
    $2::uuid,
    $3::text,
    $4::text,
    $5::text,
    $6::text,
    $7::text,
    $8::text,
    $9::text
  ) AS allowed
`;

const SENDER_SQL = `
  SELECT lower(NULLIF(btrim(si.sender_reference), '')) AS sender_reference
    FROM henvalt.delivery_requests dr
    JOIN henvalt.sending_identities si
      ON si.tenant_id = dr.tenant_id
     AND si.channel = dr.channel
     AND si.delivery_mode = dr.delivery_mode
     AND si.active IS TRUE
    JOIN henvalt.provider_configs pc
      ON pc.id = si.provider_config_id
     AND pc.tenant_id = dr.tenant_id
     AND pc.channel = dr.channel
     AND pc.active IS TRUE
     AND lower(pc.provider) = lower(si.provider)
   WHERE dr.id = $1::uuid
     AND dr.tenant_id = $2::uuid
     AND lower(si.provider) = 'mailersend'
   ORDER BY si.updated_at DESC NULLS LAST, si.created_at DESC
   LIMIT 1
`;

const POLICY_LOCK_SQL = `
  SELECT pg_advisory_lock_shared(
    hashtextextended('henvalt:mailer-send-global-eligibility', 0)
  ) AS locked
`;

const POLICY_UNLOCK_SQL = `
  SELECT pg_advisory_unlock_shared(
    hashtextextended('henvalt:mailer-send-global-eligibility', 0)
  ) AS unlocked
`;

const TENANT_LOCK_SQL = `
  SELECT pg_advisory_lock_shared(
    hashtextextended('henvalt:mailer-send-tenant:' || $1::text, 0)
  ) AS locked
`;

const TENANT_UNLOCK_SQL = `
  SELECT pg_advisory_unlock_shared(
    hashtextextended('henvalt:mailer-send-tenant:' || $1::text, 0)
  ) AS unlocked
`;

const LOCK_SQL = `
  SELECT pg_advisory_lock(
    hashtextextended(
      'henvalt:customer-communication:' || $1::text || ':' || $2::text,
      0
    )
  ) AS locked
`;

const UNLOCK_SQL = `
  SELECT pg_advisory_unlock(
    hashtextextended(
      'henvalt:customer-communication:' || $1::text || ':' || $2::text,
      0
    )
  ) AS unlocked
`;

export function createStrictDeliveryHandler({
  serviceRoleKey,
  acquireDbSession,
  fetchImpl = fetch,
  providerTimeoutMs = 8000,
}) {
  return async (req) => {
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
    if (!serviceRoleKey || typeof acquireDbSession !== "function") {
      return json(503, { error: "delivery_service_not_configured" });
    }

    const authorization = req.headers.get("authorization") ?? "";
    const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
    if (!constantTimeEqual(bearer, serviceRoleKey)) {
      return json(401, { error: "service_role_required" });
    }

    let body;
    try {
      body = await req.json();
    } catch {
      return json(400, { error: "invalid_json" });
    }

    const tenantId = body?.tenant_id;
    const deliveryRequestId = body?.delivery_request_id;
    const recipient = body?.to;
    const sender = body?.from_email;
    const fromName = body?.from_name;
    const subject = body?.subject;
    const html = body?.html_body;
    const textBody = body?.text_body;
    const replyTo = body?.reply_to;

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
    // The database envelope assertion compares both rendered representations
    // with the persisted message. Require both so neither content path can
    // bypass the immutable message contract.
    if (typeof html !== "string" || html.length < 1 || html.length > 100000 ||
        typeof textBody !== "string" || textBody.length < 1 || textBody.length > 20000) {
      return json(400, { error: "complete_message_content_required" });
    }

    let db;
    let recipientKey = "";
    let policyLockHeld = false;
    let tenantLockHeld = false;
    let recipientLockHeld = false;
    let transactionOpen = false;
    let apiToken = "";

    try {
      db = await acquireDbSession();

      // This first read is deliberately unlocked. It obtains only the identity
      // needed to choose the shared advisory key; no lifecycle row is locked.
      const identity = await db.queryObject(RECIPIENT_SQL, [deliveryRequestId, tenantId]);
      const initialRecipient = normalizeEmail(identity.rows?.[0]?.recipient);
      if (!initialRecipient || !validEmail(initialRecipient)) {
        return json(409, { error: "delivery_recipient_unavailable", henvalt_delivery_stage: "pre_provider" });
      }
      if (normalizeEmail(recipient) !== initialRecipient) {
        return json(409, { error: "delivery_recipient_mismatch", henvalt_delivery_stage: "pre_provider" });
      }
      recipientKey = initialRecipient;

      // Session-level lock uses the exact key namespace/hash used by
      // lock_customer_communication_identity's transaction-level lock.
      // Unlike an xact lock, this survives COMMIT while the provider handoff runs.
      await db.queryObject("SET lock_timeout = '3000ms'");
      // Global policy lock protects the non-tenant-scoped jurisdiction table.
      await db.queryObject(POLICY_LOCK_SQL);
      policyLockHeld = true;

      // Shared tenant lock serializes global eligibility switches (uninstall,
      // recovery settings, sender profile) without serializing concurrent sends.
      await db.queryObject(TENANT_LOCK_SQL, [tenantId]);
      tenantLockHeld = true;
      await db.queryObject(LOCK_SQL, [tenantId, recipientKey]);
      recipientLockHeld = true;

      await db.queryObject("BEGIN");
      transactionOpen = true;
      await db.queryObject("SET LOCAL statement_timeout = '10000ms'");

      // Re-read after acquiring the identity lock. If the stored recipient
      // changed between the first read and lock acquisition, fail closed.
      const currentIdentity = await db.queryObject(RECIPIENT_SQL, [deliveryRequestId, tenantId]);
      const currentRecipient = normalizeEmail(currentIdentity.rows?.[0]?.recipient);
      if (!currentRecipient || currentRecipient !== recipientKey) {
        await db.queryObject("ROLLBACK");
        transactionOpen = false;
        return json(409, { error: "delivery_recipient_changed", henvalt_delivery_stage: "pre_provider" });
      }

      // The token RPC validates the sender's verified domain, but the
      // provider payload must also use the exact active tenant sender identity.
      // The tenant session lock prevents identity rotation until handoff ends.
      const senderResult = await db.queryObject(SENDER_SQL, [deliveryRequestId, tenantId]);
      const authorizedSender = normalizeEmail(senderResult.rows?.[0]?.sender_reference);
      if (!authorizedSender || normalizeEmail(sender) !== authorizedSender) {
        await db.queryObject("ROLLBACK");
        transactionOpen = false;
        return json(409, { error: "delivery_sender_mismatch", henvalt_delivery_stage: "pre_provider" });
      }

      // Caller-provided envelope fields are untrusted. Ask the database to
      // compare every field against the persisted delivery, sender profile,
      // compliance identity and rendered message before releasing any token.
      const envelopeResult = await db.queryObject(ENVELOPE_ASSERTION_SQL, [
        tenantId,
        deliveryRequestId,
        recipient,
        sender,
        fromName,
        validEmail(replyTo) ? replyTo : sender,
        subject,
        html,
        textBody,
      ]);
      if (envelopeResult.rows?.[0]?.allowed !== true) {
        await db.queryObject("ROLLBACK");
        transactionOpen = false;
        return json(409, {
          error: "delivery_envelope_not_authorized",
          henvalt_delivery_stage: "pre_provider",
        });
      }

      // The production RPC atomically claims the request and returns the tenant
      // token only after its existing consent, suppression, sender and recovery
      // eligibility checks. The candidate migration makes its xact lock reentrant
      // under this session lock and keeps all other writers serialized.
      const tokenResult = await db.queryObject(
        "SELECT henvalt.get_mailersend_token_for_delivery($1::uuid, $2::uuid) AS provider_token",
        [tenantId, deliveryRequestId],
      );
      const tokenValue = tokenResult.rows?.[0]?.provider_token;
      if (typeof tokenValue !== "string" || tokenValue.length < 20 || tokenValue.length > 512) {
        await db.queryObject("ROLLBACK");
        transactionOpen = false;
        return json(409, { error: "tenant_provider_credential_unavailable", henvalt_delivery_stage: "pre_provider" });
      }
      apiToken = tokenValue;

      // Persist provider_claimed_at before network I/O. The session-level lock
      // remains held after COMMIT, so revocation cannot commit until handoff ends.
      await db.queryObject("COMMIT");
      transactionOpen = false;

      const tags = ["tenant:" + tenantId, "delivery:" + deliveryRequestId];
      if (isUuid(body.intervention_id)) tags.push("intervention:" + body.intervention_id);
      if (isUuid(body.correlation_id)) tags.push("correlation:" + body.correlation_id);

      const message = {
        from: { email: sender, name: fromName },
        to: [{ email: recipient }],
        reply_to: { email: validEmail(replyTo) ? replyTo : sender },
        subject,
        tags,
      };
      if (typeof html === "string" && html.length > 0) message.html = html;
      if (typeof textBody === "string" && textBody.length > 0) message.text = textBody;

      let providerResponse;
      try {
        providerResponse = await fetchImpl("https://api.mailersend.com/v1/email", {
          method: "POST",
          redirect: "error",
          signal: AbortSignal.timeout(providerTimeoutMs),
          headers: {
            authorization: "Bearer " + apiToken,
            "content-type": "application/json",
            "x-requested-with": "XMLHttpRequest",
          },
          body: JSON.stringify(message),
        });
      } catch {
        // The durable one-shot claim remains committed. Never blindly retry an
        // ambiguous provider handoff; reconcile via provider events/manual review.
        return json(502, {
          error: "provider_transport_ambiguous",
          henvalt_delivery_stage: "provider_egress",
        });
      }

      const raw = await providerResponse.text().catch(() => "");
      let providerBody = {};
      if (raw) {
        try { providerBody = JSON.parse(raw); }
        catch { providerBody = { message: raw.slice(0, 1000) }; }
      }
      const responseHeaders = {};
      const messageId = providerResponse.headers.get("x-message-id");
      if (messageId) responseHeaders["x-message-id"] = messageId;
      const normalizedBody = providerBody && typeof providerBody === "object"
        ? providerBody : { result: providerBody };
      // Preserve the deployed v1 response contract: provider status, provider
      // response body at the top level, and x-message-id passthrough.
      return json(providerResponse.status, normalizedBody, responseHeaders);
    } catch {
      if (transactionOpen && db) {
        await db.queryObject("ROLLBACK").catch(() => {});
        transactionOpen = false;
      }
      return json(503, {
        error: (policyLockHeld || tenantLockHeld || recipientLockHeld) ? "delivery_egress_failed_closed" : "delivery_database_unavailable",
        henvalt_delivery_stage: "pre_provider",
      });
    } finally {
      apiToken = "";
      if (transactionOpen && db) await db.queryObject("ROLLBACK").catch(() => {});
      if (recipientLockHeld && db) {
        await db.queryObject(UNLOCK_SQL, [tenantId, recipientKey]).catch(() => {});
      }
      if (tenantLockHeld && db) {
        await db.queryObject(TENANT_UNLOCK_SQL, [tenantId]).catch(() => {});
      }
      if (policyLockHeld && db) {
        await db.queryObject(POLICY_UNLOCK_SQL).catch(() => {});
      }
      if (db) { try { await db.release(); } catch { /* closing the session releases any remaining session lock */ } }
    }
  };
}
