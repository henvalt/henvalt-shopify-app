declare const Deno: {
  env: { get(name: string): string | undefined };
  serve(handler: (request: Request) => Response | Promise<Response>): void;
};

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

const json = (status: number, body: Record<string, unknown>, extra: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store", ...extra },
  });

function constantTimeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}
function isUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
}
function validEmail(value: unknown): value is string {
  return typeof value === "string" && value.length <= 254 &&
    /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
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
 * Candidate replacement only. The request body accepts only tenant_id and
 * delivery_request_id. All envelope fields come from authorize_delivery_request,
 * which validates the stored request, intervention, customer consent, sender,
 * provider, unsubscribe content, and stored message before returning them.
 *
 * This source is intentionally not wired to production deployment by this PR.
 */
Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json(405, { error: "method_not_allowed", henvalt_delivery_stage: "pre_provider" });
  if (!SUPABASE_URL || !SERVICE_ROLE_KEY) return json(503, { error: "delivery_service_not_configured", henvalt_delivery_stage: "pre_provider" });

  const authorization = req.headers.get("authorization") ?? "";
  const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
  if (!constantTimeEqual(bearer, SERVICE_ROLE_KEY)) return json(401, { error: "service_role_required", henvalt_delivery_stage: "pre_provider" });

  let tenantId: unknown;
  let deliveryRequestId: unknown;
  let retryJobId: unknown = null;
  let retryWorkerId: unknown = null;
  let generationNumber = 1;
  try {
    const body = await req.json();
    tenantId = body?.tenant_id;
    deliveryRequestId = body?.delivery_request_id;
    retryJobId = body?.retry_job_id ?? null;
    retryWorkerId = body?.retry_worker_id ?? null;
    generationNumber = body?.generation_number == null ? 1 : Number(body.generation_number);
  } catch {
    return json(400, { error: "invalid_json", henvalt_delivery_stage: "pre_provider" });
  }
  if (!isUuid(tenantId) || !isUuid(deliveryRequestId)) {
    return json(400, { error: "invalid_delivery_identity", henvalt_delivery_stage: "pre_provider" });
  }
  const hasRetryContext = retryJobId !== null || retryWorkerId !== null || generationNumber !== 1;
  if (!Number.isInteger(generationNumber) || generationNumber < 1 || generationNumber > 3 ||
      (hasRetryContext && (generationNumber < 2 || !isUuid(retryJobId) ||
        typeof retryWorkerId !== "string" || !/^[A-Za-z0-9._:-]{1,128}$/.test(retryWorkerId)))) {
    return json(400, { error: "invalid_retry_context", henvalt_delivery_stage: "pre_provider" });
  }

  let requestContext: Record<string, unknown> = {
    tenant_id: tenantId,
    delivery_request_id: deliveryRequestId,
    retry_job_id: retryJobId,
    retry_worker_id: retryWorkerId,
    generation_number: generationNumber,
    retry_job_claim_lost: false,
  };
  let apiToken = "";
  let claimToken = "";
  let attemptId: unknown = null;
  let fenceEpoch: number | null = null;
  let egressStarted = false;
  try {
    // Read only the identity needed to call the authoritative authorization RPC.
    // No message content, sender, or recipient is accepted from the caller.
    const requestResponse = await db(
      "/rest/v1/delivery_requests?select=id,tenant_id,intervention_id,recovery_id,opportunity_id,recipient_reference,idempotency_key" +
      "&id=eq." + encodeURIComponent(deliveryRequestId) +
      "&tenant_id=eq." + encodeURIComponent(tenantId) + "&limit=1",
    );
    if (!requestResponse.ok) return json(503, { error: "delivery_request_lookup_failed", henvalt_delivery_stage: "pre_provider" });
    const rows = await requestResponse.json().catch(() => []);
    const stored = Array.isArray(rows) ? rows[0] : null;
    if (!stored?.id || !isUuid(stored.intervention_id) || !isUuid(stored.recovery_id) ||
        !isUuid(stored.opportunity_id) || typeof stored.recipient_reference !== "string" ||
        typeof stored.idempotency_key !== "string") {
      return json(409, { ...requestContext, error: "delivery_request_identity_unavailable", henvalt_delivery_stage: "pre_provider" });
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
    if (!authorizedResponse.ok) return json(409, { ...requestContext, error: "delivery_not_authorized", henvalt_delivery_stage: "pre_provider" });
    const authorized = await authorizedResponse.json().catch(() => null);
    if (!authorized || authorized.can_send !== true) {
      return json(409, {
        ...requestContext,
        error: "delivery_not_authorized",
        reason: typeof authorized?.reason === "string" ? authorized.reason : "AUTHORIZATION_DENIED",
        henvalt_delivery_stage: "pre_provider",
      });
    }

    // Every provider envelope field is sourced from the authoritative RPC result.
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
      return json(409, { error: "authorized_delivery_envelope_invalid", henvalt_delivery_stage: "pre_provider" });
    }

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
      return json(503, {
        ...requestContext,
        error: "tenant_provider_credential_unavailable",
        henvalt_delivery_stage: "pre_provider",
      });
    }
    if (typeof claim?.provider_token !== "string" || claim.provider_token.length < 20 ||
        claim.provider_token.length > 512 || typeof claim.claim_token !== "string" ||
        !/^[a-f0-9]{64}$/i.test(claim.claim_token) || !isUuid(claim.attempt_id) ||
        !Number.isInteger(Number(claim.fence_epoch)) || Number(claim.fence_epoch) < 1) {
      return json(502, {
        ...requestContext,
        error: "delivery_claim_response_invalid",
        henvalt_delivery_stage: "pre_provider",
      });
    }
    apiToken = claim.provider_token;
    claimToken = claim.claim_token;
    attemptId = claim.attempt_id;
    fenceEpoch = Number(claim.fence_epoch);
    requestContext = { ...requestContext, attempt_id: attemptId, fence_epoch: fenceEpoch };

    // Create a per-delivery inbound reply token only after the request has
    // passed authorization and the provider credential has been released.
    // If reply routing is disabled, fall back to the connection sender profile.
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
      // Reply correlation is optional; retain the validated profile address.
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
      return json(409, {
        ...requestContext,
        error: "authorized_delivery_envelope_invalid",
        henvalt_delivery_stage: "pre_provider",
      });
    }

    const message: Record<string, unknown> = {
      from: { email: sender, name: fromName },
      to: [{ email: recipient }],
      reply_to: { email: validEmail(replyTo) ? replyTo : sender },
      subject,
      tags: ["tenant:" + tenantId, "delivery:" + deliveryRequestId],
    };
    if (typeof html === "string" && html.length > 0) message.html = html;
    if (typeof textBody === "string" && textBody.length > 0) message.text = textBody;

    const egressFenceResponse = await db("/rest/v1/rpc/begin_mailersend_delivery_egress_v2", {
      method: "POST",
      body: JSON.stringify({
        p_tenant_id: tenantId,
        p_delivery_request_id: deliveryRequestId,
        p_attempt_id: attemptId,
        p_claim_token: claimToken,
        p_fence_epoch: fenceEpoch,
        p_retry_job_id: hasRetryContext ? retryJobId : null,
        p_retry_worker_id: hasRetryContext ? retryWorkerId : null,
        p_generation_number: hasRetryContext ? generationNumber : null,
      }),
    });
    if (!egressFenceResponse.ok) return json(409, { ...requestContext, error: "provider_egress_fence_unavailable", henvalt_delivery_stage: "pre_provider" });
    const egressFenceStarted = await egressFenceResponse.json().catch(() => false);
    if (egressFenceStarted !== true) {
      if (hasRetryContext) {
        const leaseCheck = await db("/rest/v1/rpc/renew_delivery_retry_job_lease", {
          method: "POST",
          body: JSON.stringify({
            p_tenant_id: tenantId,
            p_delivery_request_id: deliveryRequestId,
            p_retry_job_id: retryJobId,
            p_retry_worker_id: retryWorkerId,
            p_generation_number: generationNumber,
          }),
        });
        const stillOwnsRetryLease = leaseCheck.ok ? await leaseCheck.json().catch(() => false) : false;
        if (stillOwnsRetryLease !== true) {
          return json(409, {
            ...requestContext,
            error: "retry_job_claim_lost",
            retry_job_claim_lost: true,
            henvalt_delivery_stage: "pre_provider",
          });
        }
      }
      return json(409, { ...requestContext, error: "provider_egress_fence_rejected", henvalt_delivery_stage: "pre_provider" });
    }
    egressStarted = true;

    let providerResponse: Response;
    try {
      providerResponse = await fetch("https://api.mailersend.com/v1/email", {
        method: "POST",
        headers: {
          authorization: "Bearer " + apiToken,
          "content-type": "application/json",
          "x-requested-with": "XMLHttpRequest",
        },
        body: JSON.stringify(message),
      });
    } catch {
      return json(502, { error: "provider_transport_ambiguous", henvalt_delivery_stage: "provider_egress" });
    }

    const raw = await providerResponse.text().catch(() => "");
    let providerBody: unknown = {};
    if (raw) {
      try { providerBody = JSON.parse(raw); }
      catch { providerBody = { message: raw.slice(0, 1000) }; }
    }
    const responseHeaders: Record<string, string> = {};
    const messageId = providerResponse.headers.get("x-message-id");
    if (messageId) responseHeaders["x-message-id"] = messageId;
    const resultBody = providerBody && typeof providerBody === "object"
      ? providerBody as Record<string, unknown> : { result: providerBody };
    return json(providerResponse.status, { ...requestContext, ...resultBody, henvalt_delivery_stage: "provider_egress" }, responseHeaders);
  } catch {
    return json(egressStarted ? 502 : 409, {
      ...requestContext,
      error: "delivery_provider_failed",
      henvalt_delivery_stage: egressStarted ? "provider_egress" : "pre_provider",
    });
  } finally {
    apiToken = "";
  }
});
