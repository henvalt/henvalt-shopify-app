const STAGING_SUPABASE_URL = "https://xidhtmrfvsgfmyltjuja.supabase.co";
const MODES = Object.freeze({
  RECOVERY: ["henvalt-recovery-scan", "henvalt-recovery-executor"],
  DELIVERY: ["henvalt-delivery-dispatcher", "henvalt-delivery-retry-worker"],
});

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
const SAFE_STATES = new Set([
  "COMPLETED", "IDLE", "PAUSED", "BLOCKED", "FAILED", "ERROR",
  "UNAVAILABLE", "PARTIAL_FAILURE", "FAILED_SAFE", "MANUAL_RECONCILIATION",
  "ACCEPTED", "REJECTED", "UNKNOWN", "RETRY_WAIT",
  "SKIPPED", "RETRY_SCHEDULED", "DELIVERY_REQUEST_CREATED", "DELIVERY_REQUEST_ALREADY_EXISTS",
]);
const SAFE_MODES = new Set(["staging_candidate_scan", "process_one"]);
const SUCCESS_STATES = new Set([
  "COMPLETED", "IDLE", "PAUSED", "ACCEPTED",
  "SKIPPED", "RETRY_SCHEDULED", "DELIVERY_REQUEST_CREATED", "DELIVERY_REQUEST_ALREADY_EXISTS",
]);

function safeSummary(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return { state: "UNKNOWN" };
  const summary = {};
  summary.state = typeof body.state === "string" && SAFE_STATES.has(body.state) ? body.state : "UNKNOWN";
  if (typeof body.mode === "string" && SAFE_MODES.has(body.mode)) summary.mode = body.mode;
  if (typeof body.ok === "boolean") summary.ok = body.ok;
  // Never forward downstream reason/error strings: even static-looking fields
  // can change over time and accidentally disclose internal or tenant data.
  return summary;
}

function workerSucceeded(httpOk, summary, stateWasProvided, allowStateLessSuccess = false) {
  if (!httpOk || summary.ok === false) return false;
  // Only the recovery scanner has an explicit {ok:true} response contract
  // without a state. Every delivery worker must return a recognized state.
  if (!stateWasProvided) return allowStateLessSuccess && summary.ok === true;
  if (summary.state === "UNKNOWN") return false;
  return SUCCESS_STATES.has(summary.state);
}

export function createWorkflowOrchestratorHandler({ supabaseUrl, serviceRoleKey, fetchImpl = fetch }) {
  const configured = supabaseUrl === STAGING_SUPABASE_URL && !!serviceRoleKey;

  async function invoke(functionName, payload = {}) {
    let response;
    try {
      response = await fetchImpl(supabaseUrl + "/functions/v1/" + functionName, {
        method: "POST",
        redirect: "error",
        headers: {
          apikey: serviceRoleKey,
          authorization: "Bearer " + serviceRoleKey,
          "content-type": "application/json",
          accept: "application/json",
        },
        body: JSON.stringify(payload),
        signal: AbortSignal.timeout(90000),
      });
    } catch {
      return { ok: false, status: 0, summary: { state: "UNAVAILABLE" } };
    }
    const body = await response.json().catch(() => null);
    const summary = safeSummary(body);
    return {
      ok: workerSucceeded(
        response.ok,
        summary,
        typeof body?.state === "string",
        functionName === "henvalt-recovery-scan",
      ),
      status: response.status,
      summary,
    };
  }

  return async (request) => {
    if (request.method !== "POST") return json(405, { error: "method_not_allowed" });
    if (!configured) return json(503, { error: "staging_orchestrator_not_configured" });
    const bearer = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1] ?? "";
    if (!equalSecret(bearer, serviceRoleKey)) return json(401, { error: "service_role_required" });

    let body = {};
    try {
      const raw = await request.text();
      if (raw.length > 1000) return json(413, { error: "request_too_large" });
      body = raw ? JSON.parse(raw) : {};
    } catch {
      return json(400, { error: "invalid_json" });
    }
    const mode = typeof body.mode === "string" ? body.mode.toUpperCase() : "";
    if (!Object.hasOwn(MODES, mode)) return json(400, { error: "unsupported_workflow_mode" });

    const steps = {};
    if (mode === "RECOVERY") {
      const scan = await invoke(MODES.RECOVERY[0]);
      steps.recovery_scan = scan.summary;
      if (!scan.ok) {
        return json(502, { state: "BLOCKED", mode, failed_step: "recovery_scan", steps });
      }
      const execution = await invoke(MODES.RECOVERY[1], { mode: "process_one" });
      steps.recovery_executor = execution.summary;
      if (!execution.ok) {
        return json(502, { state: "PARTIAL_FAILURE", mode, failed_step: "recovery_executor", steps });
      }
      return json(200, { state: "COMPLETED", mode, steps });
    }

    // Delivery workers own independent queues (generation one vs retry jobs).
    // Run both even if one reports an error so a blocked first-generation
    // queue cannot starve a leased retry job. Each worker enforces the global
    // provider-send interlock independently before any claim or provider call.
    const first = await invoke(MODES.DELIVERY[0]);
    steps.delivery_dispatcher = first.summary;
    const retry = await invoke(MODES.DELIVERY[1]);
    steps.delivery_retry_worker = retry.summary;
    const allOk = first.ok && retry.ok;
    const bothPaused = allOk &&
      first.summary.state === "PAUSED" && retry.summary.state === "PAUSED";
    return json(allOk ? 200 : 502, {
      state: bothPaused ? "PAUSED" : allOk ? "COMPLETED" : "PARTIAL_FAILURE",
      mode,
      steps,
    });
  };
}

export { STAGING_SUPABASE_URL, MODES };
