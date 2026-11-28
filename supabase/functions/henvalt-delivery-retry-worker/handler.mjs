const STAGING_SUPABASE_URL = "https://xidhtmrfvsgfmyltjuja.supabase.co";
const WORKER_ID = "henvalt_delivery_retry_worker_v1";
const JOB_TYPE = "execute_delivery_retry_generation";

const json = (status, body) => new Response(JSON.stringify(body), {
  status,
  headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
});

function equalSecret(a, b) {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}
function isUuid(v) {
  return typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);
}
function validEmail(v) {
  return typeof v === "string" && v.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v);
}
function senderName(settings, metadata) {
  const compliance = settings?.messaging_compliance || {};
  const profile = compliance.sender_profile || {};
  const suggestion = compliance.sender_profile_suggestion || {};
  const confirmed = profile.merchant_confirmed === true;
  return String((confirmed && profile.legal_business_name) || suggestion.shop_name || metadata?.from_name || "HENVALT").trim().slice(0, 120) || "HENVALT";
}

export function createDeliveryRetryWorkerHandler({ supabaseUrl, serviceRoleKey, fetchImpl = fetch }) {
  const configured = supabaseUrl === STAGING_SUPABASE_URL && !!serviceRoleKey;

  async function rest(path, options = {}) {
    return fetchImpl(supabaseUrl + path, {
      redirect: "error",
      ...options,
      headers: {
        apikey: serviceRoleKey,
        authorization: "Bearer " + serviceRoleKey,
        accept: "application/json",
        ...(options.headers || {}),
      },
    });
  }
  async function rpc(name, args) {
    const response = await rest("/rest/v1/rpc/" + name, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "accept-profile": "henvalt",
        "content-profile": "henvalt",
      },
      body: JSON.stringify(args),
    });
    if (!response.ok) throw new Error("rpc_" + name + "_failed");
    return response.json();
  }
  async function retryClaim(jobId, delay, reason) {
    try {
      return await rpc("retry_job", {
        p_job_id: jobId, p_worker_id: WORKER_ID,
        p_error: String(reason || "retry_worker_transient_failure").slice(0, 300),
        p_delay_seconds: delay,
      });
    } catch { return false; }
  }
  async function deadLetter(jobId, reason) {
    try {
      return await rpc("dead_letter_job", {
        p_job_id: jobId, p_worker_id: WORKER_ID,
        p_error: String(reason || "retry_worker_manual_reconciliation").slice(0, 300),
      });
    } catch { return false; }
  }
  async function finish(jobId) {
    const completed = await rpc("complete_job", { p_job_id: jobId, p_worker_id: WORKER_ID });
    if (completed !== true) throw new Error("retry_job_completion_not_confirmed");
    return true;
  }
  async function record(deliveryRequestId, status, response, messageId = null, retryable = false, errorClass = null) {
    const attemptId = await rpc("record_delivery_result", {
      p_delivery_request_id: deliveryRequestId,
      p_provider: "MAILERSEND",
      p_provider_message_id: messageId,
      p_provider_status_code: status,
      p_state: response,
      p_error_class: errorClass,
      p_retryable: retryable,
      p_provider_response: { worker: WORKER_ID, stage: response === "UNKNOWN" ? "ambiguous" : "recorded" },
    });
    if (!isUuid(attemptId)) throw new Error("delivery_result_not_durable");
    return attemptId;
  }

  return async (request) => {
    if (request.method !== "POST") return json(405, { error: "method_not_allowed" });
    if (!configured) return json(503, { state: "BLOCKED", reason: "staging_retry_worker_not_configured" });
    const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
    if (!equalSecret(bearer, serviceRoleKey)) return json(401, { error: "service_role_required" });

    let jobId = null;
    let phase = "provider_control_check";
    try {
      // The global send interlock is checked BEFORE claiming any retry job.
      const controlResponse = await rest("/rest/v1/provider_send_control?control_key=eq.global&select=provider_sending_enabled&limit=1", {
        headers: { "accept-profile": "henvalt" },
      });
      if (!controlResponse.ok) return json(503, { state: "BLOCKED", reason: "provider_control_unavailable" });
      const controls = await controlResponse.json();
      if (!Array.isArray(controls) || controls[0]?.provider_sending_enabled !== true) {
        return json(200, { state: "PAUSED", reason: "provider_sending_disabled" });
      }

      phase = "claim_retry_job";
      const claimed = await rpc("claim_next_job", {
        p_worker_id: WORKER_ID,
        p_job_types: [JOB_TYPE],
      });
      const job = Array.isArray(claimed) ? claimed[0] : null;
      if (!job) return json(200, { state: "IDLE", processed: 0 });
      jobId = job.id;
      if (!isUuid(jobId) || job.job_type !== JOB_TYPE || job.status !== "CLAIMED" || job.locked_by !== WORKER_ID) {
        if (isUuid(jobId)) await deadLetter(jobId, "RETRY_JOB_CLAIM_IDENTITY_INVALID");
        return json(409, { state: "BLOCKED", reason: "retry_job_claim_identity_invalid" });
      }

      const payload = job.payload || {};
      const tenantId = payload.tenant_id;
      const interventionId = payload.intervention_id;
      const deliveryRequestId = payload.delivery_request_id;
      const generationNumber = Number(payload.generation_number);
      if (!isUuid(tenantId) || !isUuid(interventionId) || !isUuid(deliveryRequestId) || ![2, 3].includes(generationNumber)) {
        await deadLetter(jobId, "RETRY_JOB_PAYLOAD_INVALID");
        return json(409, { state: "BLOCKED", reason: "retry_job_payload_invalid" });
      }

      phase = "load_retry_envelope";
      const envelopeRows = await rpc("load_delivery_retry_envelope", {
        p_job_id: jobId,
        p_worker_id: WORKER_ID,
        p_tenant_id: tenantId,
        p_intervention_id: interventionId,
        p_delivery_request_id: deliveryRequestId,
        p_generation_number: generationNumber,
      });
      const envelope = Array.isArray(envelopeRows) ? envelopeRows[0] : null;
      if (!envelope || envelope.delivery_request_id !== deliveryRequestId ||
          envelope.tenant_id !== tenantId || envelope.intervention_id !== interventionId ||
          !validEmail(envelope.recipient) || !envelope.subject ||
          (!envelope.html_body && !envelope.text_body) || !envelope.idempotency_key) {
        const failed = await rpc("fail_delivery_retry_envelope_safely", {
          p_tenant_id: tenantId,
          p_intervention_id: interventionId,
          p_delivery_request_id: deliveryRequestId,
          p_generation_number: generationNumber,
          p_retry_job_id: jobId,
          p_retry_worker_id: WORKER_ID,
        });
        phase = "complete_retry_job";
      const completed = await finish(jobId);
        return json(200, { state: "FAILED_SAFE", action: failed?.action || "UNKNOWN", job_completed: completed === true });
      }

      phase = "load_delivery_context";
      const contextRows = await rpc("get_intervention_delivery_context", { p_intervention_id: interventionId });
      const context = Array.isArray(contextRows) ? contextRows[0] : null;
      if (!context || context.tenant_id !== tenantId || context.intervention_id !== interventionId ||
          context.channel !== "EMAIL" || String(context.provider).toUpperCase() !== "MAILERSEND" ||
          !validEmail(context.sender_reference)) {
        await retryClaim(jobId, 120, "retry_sender_context_unavailable");
        return json(200, { state: "RETRY_WAIT", reason: "sender_context_unavailable" });
      }

      phase = "load_tenant_settings";
      const tenantResponse = await rest("/rest/v1/tenants?id=eq." + encodeURIComponent(tenantId) + "&select=settings&limit=1", {
        headers: { "accept-profile": "henvalt" },
      });
      if (!tenantResponse.ok) {
        await retryClaim(jobId, 120, "retry_tenant_settings_unavailable");
        return json(200, { state: "RETRY_WAIT", reason: "tenant_settings_unavailable" });
      }
      const tenants = await tenantResponse.json();
      const tenant = Array.isArray(tenants) ? tenants[0] : null;
      if (!tenant) {
        await retryClaim(jobId, 300, "retry_tenant_missing");
        return json(200, { state: "RETRY_WAIT", reason: "tenant_unavailable" });
      }

      phase = "load_sending_identity";
      const identityResponse = await rest(
        "/rest/v1/sending_identities?tenant_id=eq." + encodeURIComponent(tenantId) +
        "&channel=eq.EMAIL&delivery_mode=eq." + encodeURIComponent(envelope.delivery_mode) +
        "&active=eq.true&select=metadata,sender_reference&order=created_at.desc&limit=1",
        { headers: { "accept-profile": "henvalt" } },
      );
      if (!identityResponse.ok) {
        await retryClaim(jobId, 120, "retry_sending_identity_unavailable");
        return json(200, { state: "RETRY_WAIT", reason: "sending_identity_unavailable" });
      }
      const identities = await identityResponse.json();
      const identity = Array.isArray(identities) ? identities[0] : null;
      if (!identity || identity.sender_reference?.toLowerCase() !== context.sender_reference.toLowerCase()) {
        await retryClaim(jobId, 300, "retry_sender_identity_mismatch");
        return json(200, { state: "RETRY_WAIT", reason: "sender_identity_mismatch" });
      }

      phase = "authorize_retry_lease";
      const authorization = await rpc("authorize_delivery_request_with_retry_lease", {
        p_tenant_id: tenantId,
        p_delivery_request_id: deliveryRequestId,
        p_intervention_id: interventionId,
        p_recovery_id: envelope.recovery_id,
        p_opportunity_id: envelope.opportunity_id,
        p_recipient: envelope.recipient,
        p_idempotency_key: envelope.idempotency_key,
        p_retry_job_id: jobId,
        p_retry_worker_id: WORKER_ID,
        p_generation_number: generationNumber,
      });
      if (authorization?.can_send !== true) {
        await deadLetter(jobId, "RETRY_AUTHORIZATION_" + String(authorization?.reason || "DENIED"));
        return json(409, { state: "BLOCKED", reason: "retry_authorization_denied" });
      }

      const fromName = senderName(tenant.settings, identity.metadata);
      const candidateReplyTo = identity.metadata?.reply_to;
      const replyTo = validEmail(candidateReplyTo) ? candidateReplyTo : context.sender_reference;
      phase = "render_message";
      const htmlBody = await rpc("render_sender_identity_footer", {
        p_tenant_id: tenantId, p_html: envelope.html_body || "",
      });
      const textBody = envelope.text_body ||
        await rpc("render_email_plain_text", { p_html: htmlBody });
      if ((!htmlBody || typeof htmlBody !== "string") && (!textBody || typeof textBody !== "string")) {
        await retryClaim(jobId, 120, "retry_message_render_failed");
        return json(200, { state: "RETRY_WAIT", reason: "message_render_failed" });
      }

      phase = "protected_provider_dispatch";
      const deliveryResponse = await rest("/functions/v1/henvalt-mailersend-delivery", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          tenant_id: tenantId,
          delivery_request_id: deliveryRequestId,
          intervention_id: interventionId,
          correlation_id: envelope.correlation_id,
          to: envelope.recipient,
          from_email: context.sender_reference,
          from_name: fromName,
          reply_to: replyTo,
          subject: envelope.subject,
          html_body: htmlBody || "",
          text_body: textBody || "",
          retry_job_id: jobId,
          retry_worker_id: WORKER_ID,
          generation_number: generationNumber,
        }),
      });
      const providerBody = await deliveryResponse.json().catch(() => ({}));
      const stage = providerBody?.henvalt_delivery_stage || null;
      const providerMessageId = deliveryResponse.headers.get("x-message-id") || providerBody?.message_id || null;

      if (stage === "pre_provider") {
        const err = String(providerBody?.error || "delivery_preflight_rejected");
        if (err === "tenant_provider_credential_unavailable" || err === "delivery_service_not_configured") {
          await retryClaim(jobId, 300, err);
          return json(200, { state: "RETRY_WAIT", reason: err });
        }
        const attemptId = await record(deliveryRequestId, deliveryResponse.status, "REJECTED", null, false, err.toUpperCase().slice(0, 100));
        const completed = await finish(jobId);
        return json(200, { state: "REJECTED", attempt_id: attemptId, job_completed: completed === true });
      }

      if (stage !== "provider_response" && providerBody?.error !== "provider_transport_ambiguous") {
        // Once authorization has been granted, an unclassified response is
        // treated as ambiguous; never requeue a potentially accepted email.
        phase = "record_unknown_outcome";
        const attemptId = await record(deliveryRequestId, deliveryResponse.status, "UNKNOWN", null, false, "UNCLASSIFIED_PROVIDER_RESPONSE");
        const completed = await finish(jobId);
        return json(200, { state: "UNKNOWN", attempt_id: attemptId, job_completed: completed === true });
      }

      if (providerBody?.error === "provider_transport_ambiguous") {
        phase = "record_ambiguous_outcome";
        const attemptId = await record(deliveryRequestId, deliveryResponse.status, "UNKNOWN", null, false, "PROVIDER_TRANSPORT_AMBIGUOUS");
        const completed = await finish(jobId);
        return json(200, { state: "UNKNOWN", attempt_id: attemptId, job_completed: completed === true });
      }

      const accepted = deliveryResponse.status >= 200 && deliveryResponse.status < 300;
      const retryable = !accepted && (deliveryResponse.status === 429 || deliveryResponse.status >= 500);
      const state = accepted ? "ACCEPTED" : "FAILED";
      phase = "record_provider_outcome";
      const attemptId = await record(
        deliveryRequestId, deliveryResponse.status, state,
        typeof providerMessageId === "string" ? providerMessageId : null,
        retryable,
        accepted ? null : "MAILERSEND_HTTP_" + deliveryResponse.status,
      );
      const completed = await finish(jobId);
      return json(200, { state, attempt_id: attemptId, job_completed: completed === true });
    } catch {
      if (jobId) {
        // A failure before we can classify provider egress is not safe to
        // auto-repeat. The job is dead-lettered for manual reconciliation.
        await deadLetter(jobId, "RETRY_WORKER_UNEXPECTED_FAILURE_MANUAL_RECONCILIATION");
        return json(503, { state: "MANUAL_RECONCILIATION", reason: "retry_worker_failed_after_claim", phase });
      }
      return json(503, { state: "BLOCKED", reason: "retry_worker_unavailable" });
    }
  };
}

export { STAGING_SUPABASE_URL, WORKER_ID, JOB_TYPE };
