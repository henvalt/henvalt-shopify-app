const json = (status, body, extra = {}) => new Response(JSON.stringify(body), {
  status,
  headers: {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    ...extra,
  },
});

function preProviderJson(status, error, context = {}) {
  return json(status, { ...context, error, henvalt_delivery_stage: "pre_provider" });
}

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
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function validEmail(value) {
  return typeof value === "string" &&
    value.length <= 254 &&
    /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
}

async function signEgressProxyRequest(secret, timestamp, rawBody) {
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(timestamp + "." + rawBody));
  return [...new Uint8Array(digest)].map((value) => value.toString(16).padStart(2, "0")).join("");
}

export function createDeliveryHandler({ supabaseUrl, serviceRoleKey, egressProxyUrl = "", egressProxySecret = "", fetchImpl = fetch }) {
  const db = (path, init = {}) => fetchImpl(supabaseUrl + path, {
    ...init,
    redirect: "error",
    headers: {
      apikey: serviceRoleKey,
      authorization: "Bearer " + serviceRoleKey,
      "content-type": "application/json",
      accept: "application/json",
      "accept-profile": "henvalt",
      "content-profile": "henvalt",
      ...(init.headers || {}),
    },
  });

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
    if (!supabaseUrl || !serviceRoleKey) return preProviderJson(503, "delivery_service_not_configured");

    const authorization = req.headers.get("authorization") ?? "";
    const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
    if (!constantTimeEqual(bearer, serviceRoleKey)) return preProviderJson(401, "service_role_required");

    let tenantId;
    let deliveryRequestId;
    let retryJobId = null;
    let retryWorkerId = null;
    let generationNumber = 1;
    try {
      const body = await req.json();
      tenantId = body?.tenant_id;
      deliveryRequestId = body?.delivery_request_id;
      retryJobId = body?.retry_job_id ?? null;
      retryWorkerId = body?.retry_worker_id ?? null;
      generationNumber = body?.retry_generation_number != null
        ? Number(body.retry_generation_number)
        : (body?.generation_number == null ? 1 : Number(body.generation_number));
    } catch {
      return preProviderJson(400, "invalid_json");
    }
    if (!isUuid(tenantId) || !isUuid(deliveryRequestId)) {
      return preProviderJson(400, "invalid_delivery_identity");
    }

    const hasRetryContext = retryJobId !== null || retryWorkerId !== null || generationNumber !== 1;
    if (!Number.isInteger(generationNumber) || generationNumber < 1 || generationNumber > 3 ||
        (hasRetryContext && (generationNumber < 2 || !isUuid(retryJobId) ||
          typeof retryWorkerId !== "string" || !/^[A-Za-z0-9._:-]{1,128}$/.test(retryWorkerId)))) {
      return preProviderJson(400, "invalid_retry_context");
    }

    let requestContext = {
      tenant_id: tenantId,
      delivery_request_id: deliveryRequestId,
      retry_job_id: retryJobId,
      retry_worker_id: retryWorkerId,
      generation_number: generationNumber,
      retry_job_claim_lost: false,
      delivery_claim_lost: false,
    };
    let apiToken = "";
    let claimToken = "";
    let attemptId = null;
    let fenceEpoch = null;
    let egressStarted = false;

    try {
      // Caller supplies identity only. All recipient/message fields are loaded
      // from the stored request and returned by the authoritative authorization RPC.
      const requestResponse = await db(
        "/rest/v1/delivery_requests?select=id,tenant_id,intervention_id,recovery_id,opportunity_id,recipient_reference,idempotency_key" +
        "&id=eq." + encodeURIComponent(deliveryRequestId) +
        "&tenant_id=eq." + encodeURIComponent(tenantId) + "&limit=1",
      );
      if (!requestResponse.ok) {
        return preProviderJson(503, "delivery_request_lookup_failed", requestContext);
      }
      const rows = await requestResponse.json().catch(() => []);
      const stored = Array.isArray(rows) ? rows[0] : null;
      if (!stored?.id || !isUuid(stored.intervention_id) || !isUuid(stored.recovery_id) ||
          !isUuid(stored.opportunity_id) || typeof stored.recipient_reference !== "string" ||
          typeof stored.idempotency_key !== "string") {
        return preProviderJson(409, "delivery_request_identity_unavailable", requestContext);
      }
      requestContext = {
        ...requestContext,
        intervention_id: stored.intervention_id,
        recovery_id: stored.recovery_id,
        opportunity_id: stored.opportunity_id,
      };

      const authorizedResponse = await db("/rest/v1/rpc/authorize_delivery_request", {
        method: "POST",
        body: JSON.stringify({
          p_tenant_id: tenantId,
          p_delivery_request_id: deliveryRequestId,
          p_intervention_id: stored.intervention_id,
          p_recovery_id: stored.recovery_id,
          p_opportunity_id: stored.opportunity_id,
          p_recipient: stored.recipient_reference,
          p_idempotency_key: stored.idempotency_key,
        }),
      });
      if (!authorizedResponse.ok) {
        return preProviderJson(authorizedResponse.status >= 500 ? 503 : 409, "delivery_not_authorized", requestContext);
      }
      const authorized = await authorizedResponse.json().catch(() => null);
      if (!authorized || authorized.can_send !== true) {
        return json(409, {
          ...requestContext,
          error: "delivery_not_authorized",
          reason: typeof authorized?.reason === "string" ? authorized.reason : "AUTHORIZATION_DENIED",
          henvalt_delivery_stage: "pre_provider",
        });
      }

      const recipient = authorized.to;
      const sender = authorized.from_email;
      const fromName = authorized.from_name;
      const subject = authorized.subject;
      const html = authorized.html_body;
      const textBody = authorized.text_body;
      let replyTo = authorized.reply_to;
      if (!validEmail(recipient) || !validEmail(sender) ||
          (replyTo != null && replyTo !== "" && !validEmail(replyTo)) ||
          typeof fromName !== "string" || fromName.trim().length < 1 || fromName.length > 120 ||
          typeof subject !== "string" || subject.trim().length < 1 || subject.length > 200 ||
          ((typeof html !== "string" || html.length < 1 || html.length > 100000) &&
           (typeof textBody !== "string" || textBody.length < 1 || textBody.length > 20000)) ||
          String(authorized.provider ?? "").toLowerCase() !== "mailersend") {
        return preProviderJson(409, "authorized_delivery_envelope_invalid", requestContext);
      }

      // Refresh retry ownership before any provider credential can be released.
      if (hasRetryContext) {
        const leaseResponse = await db("/rest/v1/rpc/renew_delivery_retry_job_lease", {
          method: "POST",
          body: JSON.stringify({
            p_tenant_id: tenantId,
            p_delivery_request_id: deliveryRequestId,
            p_retry_job_id: retryJobId,
            p_retry_worker_id: retryWorkerId,
            p_generation_number: generationNumber,
          }),
        });
        const leaseRenewed = leaseResponse.ok ? await leaseResponse.json().catch(() => false) : false;
        if (leaseRenewed !== true) {
          return json(409, {
            ...requestContext,
            error: "retry_job_claim_lost",
            retry_job_claim_lost: true,
            henvalt_delivery_stage: "pre_provider",
          });
        }
      }

      // Atomic credential release + fenced attempt creation. The token and
      // claim token remain inside this handler and are never returned to n8n.
      const claimResponse = await db("/rest/v1/rpc/claim_mailersend_delivery_v2", {
        method: "POST",
        body: JSON.stringify({
          p_tenant_id: tenantId,
          p_delivery_request_id: deliveryRequestId,
          p_worker_id: "edge-" + crypto.randomUUID(),
          p_lease_seconds: 120,
        }),
      });
      const claim = await claimResponse.json().catch(() => null);
      if (!claimResponse.ok) {
        const claimError = String(claim?.message || claim?.error || "");
        if (/DELIVERY_CLAIM_(NOT_AVAILABLE|RACE_LOST)/i.test(claimError)) {
          return json(409, {
            ...requestContext,
            error: "delivery_claim_lost",
            delivery_claim_lost: true,
            henvalt_delivery_stage: "pre_provider",
          });
        }
        return preProviderJson(503, "tenant_provider_credential_unavailable", requestContext);
      }
      if (typeof claim?.provider_token !== "string" || claim.provider_token.length < 20 ||
          claim.provider_token.length > 512 || typeof claim.claim_token !== "string" ||
          !/^[a-f0-9]{64}$/i.test(claim.claim_token) || !isUuid(claim.attempt_id) ||
          !Number.isInteger(Number(claim.fence_epoch)) || Number(claim.fence_epoch) < 1) {
        return preProviderJson(502, "delivery_claim_response_invalid", requestContext);
      }
      apiToken = claim.provider_token;
      claimToken = claim.claim_token;
      attemptId = claim.attempt_id;
      fenceEpoch = Number(claim.fence_epoch);
      requestContext = { ...requestContext, attempt_id: attemptId, fence_epoch: fenceEpoch };

      // Reply routing is connection-scoped and correlated to this request.
      try {
        const replyToResponse = await db("/rest/v1/rpc/get_mailersend_reply_to_for_delivery", {
          method: "POST",
          body: JSON.stringify({ p_tenant_id: tenantId, p_delivery_request_id: deliveryRequestId }),
        });
        if (replyToResponse.ok) {
          const replyToValue = await replyToResponse.json().catch(() => null);
          if (validEmail(replyToValue)) replyTo = replyToValue;
        }
      } catch {
        replyTo = authorized.reply_to;
      }

      const envelopeAssertionResponse = await db("/rest/v1/rpc/assert_mailersend_delivery_envelope", {
        method: "POST",
        body: JSON.stringify({
          p_tenant_id: tenantId,
          p_delivery_request_id: deliveryRequestId,
          p_to: recipient,
          p_from_email: sender,
          p_from_name: fromName,
          p_reply_to: replyTo,
          p_subject: subject,
          p_html_body: html,
          p_text_body: textBody,
        }),
      });
      const envelopeAssertion = envelopeAssertionResponse.ok
        ? await envelopeAssertionResponse.json().catch(() => false)
        : false;
      if (envelopeAssertion !== true) {
        return preProviderJson(envelopeAssertionResponse.status >= 500 ? 503 : 409, "authorized_delivery_envelope_invalid", requestContext);
      }

      const message = {
        from: { email: sender, name: fromName },
        to: [{ email: recipient }],
        reply_to: { email: validEmail(replyTo) ? replyTo : sender },
        subject,
        tags: ["tenant:" + tenantId, "delivery:" + deliveryRequestId],
      };
      if (typeof html === "string" && html.length > 0) message.html = html;
      if (typeof textBody === "string" && textBody.length > 0) message.text = textBody;

      if (!egressProxyUrl || !egressProxySecret) {
        return preProviderJson(503, "session_locked_egress_proxy_not_configured", requestContext);
      }

      const proxyPayload = {
        mode: "v2",
        tenant_id: tenantId,
        delivery_request_id: deliveryRequestId,
        attempt_id: attemptId,
        claim_token: claimToken,
        fence_epoch: fenceEpoch,
        retry_job_id: hasRetryContext ? retryJobId : null,
        retry_worker_id: hasRetryContext ? retryWorkerId : null,
        generation_number: hasRetryContext ? generationNumber : null,
        provider_token: apiToken,
        message,
      };
      const proxyRawBody = JSON.stringify(proxyPayload);
      const proxyTimestamp = String(Math.floor(Date.now() / 1000));
      const proxySignature = await signEgressProxyRequest(egressProxySecret, proxyTimestamp, proxyRawBody);

      let proxyResponse;
      let proxyBody;
      try {
        proxyResponse = await fetchImpl(egressProxyUrl, {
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
        const proxyRawResponse = await proxyResponse.text().catch(() => "");
        try { proxyBody = JSON.parse(proxyRawResponse); }
        catch { proxyBody = null; }
      } catch {
        // The proxy may have completed provider handoff before its response was lost.
        // Preserve ambiguity; never make a second provider attempt from this handler.
        egressStarted = true;
        return json(502, {
          ...requestContext,
          error: "provider_transport_ambiguous",
          henvalt_delivery_stage: "provider_egress",
        });
      }

      if (!proxyBody || typeof proxyBody !== "object") {
        egressStarted = true;
        return json(502, {
          ...requestContext,
          error: "egress_proxy_response_ambiguous",
          henvalt_delivery_stage: "provider_egress",
        });
      }
      if (proxyBody.stage !== "provider_egress" && proxyBody.stage !== "pre_provider") {
        egressStarted = true;
        return json(502, {
          ...requestContext,
          error: "egress_proxy_response_stage_invalid",
          henvalt_delivery_stage: "provider_egress",
        });
      }
      egressStarted = proxyBody.stage === "provider_egress";
      const responseHeaders = {};
      if (typeof proxyBody.provider_message_id === "string") {
        responseHeaders["x-message-id"] = proxyBody.provider_message_id;
      }
      return json(proxyResponse.status, {
        ...requestContext,
        ...proxyBody,
        henvalt_delivery_stage: egressStarted ? "provider_egress" : "pre_provider",
      }, responseHeaders);
    } catch {
      return json(egressStarted ? 502 : 409, {
        ...requestContext,
        error: "delivery_provider_failed",
        henvalt_delivery_stage: egressStarted ? "provider_egress" : "pre_provider",
      });
    } finally {
      apiToken = "";
      claimToken = "";
    }
  };
}
