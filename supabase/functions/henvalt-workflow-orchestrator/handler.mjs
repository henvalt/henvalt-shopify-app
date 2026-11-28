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

// Summaries are intentionally allowlisted and bounded: downstream error strings
// may contain customer data, credentials, or internal diagnostics.
function safeSummary(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) return { state: "UNKNOWN" };
  const summary = {};
  if (typeof body.state === "string") summary.state = body.state.slice(0, 40);
  if (typeof body.mode === "string") summary.mode = body.mode.slice(0, 40);
  if (typeof body.ok === "boolean") summary.ok = body.ok;
  for (const key of ["reason", "error"]) {
    if (typeof body[key] === "string" && /^[a-zA-Z0-9_-]{1,64}$/.test(body[key])) {
      summary[key] = body[key];
    }
  }
  return summary;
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
    // Treat explicit worker-level failure as failure even when the HTTP status
    // is 2xx; this prevents a false COMPLETED orchestration result.
    const workerOk = response.ok && summary.ok !== false &&
      !["FAILED", "ERROR", "BLOCKED", "UNAVAILABLE"].includes(summary.state);
    return { ok: workerOk, status: response.status, summary };
  }

  return async (request) => {
    if (request.method !== "POST") return json(405, { error: "method_not_allowed" });
    if (!configured) return json(503, { error: "staging_orchestrator_not_configured" });
    const bearer = request.headers.get("authorization")?.match(/^Bearer\\s+(.+)$/i)?.[1] ?? "";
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

    // Delivery queues are independent; attempt both, preserving failure isolation.
    const first = await invoke(MODES.DELIVERY[0]);
    steps.delivery_dispatcher = first.summary;
    const retry = await invoke(MODES.DELIVERY[1]);
    steps.delivery_retry_worker = retry.summary;
    const allOk = first.ok && retry.ok;
    const bothPaused = [first, retry].every((result) => result.ok && result.summary.state === "PAUSED");
    return json(allOk ? 200 : 502, {
      state: bothPaused ? "PAUSED" : allOk ? "COMPLETED" : "PARTIAL_FAILURE",
      mode,
      steps,
    });
  };
}

export { STAGING_SUPABASE_URL, MODES };
