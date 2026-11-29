import test from "node:test";
import assert from "node:assert/strict";
import { createWorkflowOrchestratorHandler, STAGING_SUPABASE_URL, MODES } from "../supabase/functions/henvalt-workflow-orchestrator/handler.mjs";

const key = "service-role-test-key";
const request = (mode, token = key) => new Request("https://staging.test/functions/v1/henvalt-workflow-orchestrator", {
  method: "POST",
  headers: { ...(token ? { authorization: "Bearer " + token } : {}), "content-type": "application/json" },
  body: JSON.stringify({ mode }),
});
const create = (fetchImpl) => createWorkflowOrchestratorHandler({
  supabaseUrl: STAGING_SUPABASE_URL, serviceRoleKey: key, fetchImpl,
});

test("authenticates and pins the orchestrator to staging before invoking workers", async () => {
  let calls = 0;
  const handler = create(async () => { calls++; throw new Error("unexpected"); });
  assert.equal((await handler(new Request("https://staging.test", { method: "GET" }))).status, 405);
  assert.equal((await handler(request("RECOVERY", "wrong"))).status, 401);
  const production = createWorkflowOrchestratorHandler({
    supabaseUrl: "https://ocyplckdojdubyrsxcxa.supabase.co", serviceRoleKey: key,
    fetchImpl: async () => { calls++; throw new Error("unexpected"); },
  });
  assert.equal((await production(request("RECOVERY"))).status, 503);
  assert.equal(calls, 0);
});

test("rejects unknown workflow modes", async () => {
  const handler = create(async () => { throw new Error("must not invoke"); });
  const response = await handler(request("SOMETHING_ELSE"));
  assert.equal(response.status, 400);
  assert.deepEqual(await response.json(), { error: "unsupported_workflow_mode" });
});

test("recovery workflow runs candidate scan before one recovery execution", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    calls.push({ name: url.split("/").pop(), body: JSON.parse(options.body) });
    return Response.json(calls.length === 1
      ? { ok: true, mode: "staging_candidate_scan" }
      : { state: "IDLE", processed: 0 });
  });
  const response = await handler(request("recovery"));
  assert.equal(response.status, 200);
  assert.deepEqual(calls.map(c => c.name), MODES.RECOVERY);
  assert.deepEqual(calls[1].body, { mode: "process_one" });
  assert.deepEqual(await response.json(), {
    state: "COMPLETED",
    mode: "RECOVERY",
    steps: {
      recovery_scan: { state: "UNKNOWN", ok: true, mode: "staging_candidate_scan" },
      recovery_executor: { state: "IDLE" },
    },
  });
});

test("recovery execution is not invoked when candidate scan fails", async () => {
  const calls = [];
  const handler = create(async (url) => {
    calls.push(url);
    return Response.json({ error: "safe_scan_failure" }, { status: 502 });
  });
  const response = await handler(request("RECOVERY"));
  assert.equal(response.status, 502);
  assert.equal(calls.length, 1);
  assert.ok(calls[0].endsWith("/henvalt-recovery-scan"));
  assert.deepEqual(await response.json(), {
    state: "BLOCKED", mode: "RECOVERY", failed_step: "recovery_scan",
    steps: { recovery_scan: { state: "UNKNOWN" } },
  });
});

test("delivery workflow runs both independent workers even if the first is blocked", async () => {
  const calls = [];
  const handler = create(async (url, options = {}) => {
    calls.push({ name: url.split("/").pop(), authorization: options.headers.authorization });
    if (calls.length === 1) return Response.json({ state: "PAUSED", reason: "provider_sending_disabled" });
    return Response.json({ state: "PAUSED", reason: "provider_sending_disabled" });
  });
  const response = await handler(request("DELIVERY"));
  assert.equal(response.status, 200);
  assert.deepEqual(calls.map(c => c.name), MODES.DELIVERY);
  assert.ok(calls.every(c => c.authorization === "Bearer " + key));
  assert.deepEqual(await response.json(), {
    state: "PAUSED",
    mode: "DELIVERY",
    steps: {
      delivery_dispatcher: { state: "PAUSED" },
      delivery_retry_worker: { state: "PAUSED" },
    },
  });
});

test("delivery workflow still attempts retry worker after dispatcher transport failure", async () => {
  const calls = [];
  const handler = create(async (url) => {
    calls.push(url);
    if (calls.length === 1) throw new Error("network unavailable");
    return Response.json({ state: "IDLE" });
  });
  const response = await handler(request("DELIVERY"));
  assert.equal(response.status, 502);
  assert.equal(calls.length, 2);
  const result = await response.json();
  assert.equal(result.state, "PARTIAL_FAILURE");
  assert.deepEqual(result.steps, {
    delivery_dispatcher: { state: "UNAVAILABLE" },
    delivery_retry_worker: { state: "IDLE" },
  });
});

test("summary output rejects arbitrary reason and error strings and unknown statuses", async () => {
  const handler = create(async () => Response.json({
    state: "CUSTOMER_EMAIL_leaked",
    mode: "private_mode",
    reason: "customer@example.test",
    error: "database password=secret",
    ok: true,
  }));
  const response = await handler(request("DELIVERY"));
  const body = await response.text();
  assert.equal(body.includes("customer@example.test"), false);
  assert.equal(body.includes("database password"), false);
  assert.equal(body.includes("private_mode"), false);
  assert.equal(body.includes("CUSTOMER_EMAIL_leaked"), false);
  assert.match(body, /"state":"UNKNOWN"/);
  assert.doesNotMatch(body, /"error"/);
  assert.doesNotMatch(body, /"reason"/);
});

test("summaries never forward identifiers or arbitrary worker payload fields", async () => {
  const handler = create(async () => Response.json({
    state: "IDLE",
    customer_email: "private@example.test",
    delivery_request_id: "sensitive-id",
    debug: "internal",
  }));
  const response = await handler(request("DELIVERY"));
  const body = await response.text();
  assert.equal(body.includes("private@example.test"), false);
  assert.equal(body.includes("sensitive-id"), false);
  assert.equal(body.includes("internal"), false);
});

test("HTTP 200 with retry or unresolved delivery state is not reported as success", async () => {
  for (const state of ["RETRY_WAIT", "MANUAL_RECONCILIATION", "UNKNOWN", "FAILED", "REJECTED"]) {
    let calls = 0;
    const handler = create(async () => {
      calls++;
      return Response.json({ state });
    });
    const response = await handler(request("DELIVERY"));
    assert.equal(response.status, 502, state);
    assert.equal((await response.json()).state, "PARTIAL_FAILURE", state);
    assert.equal(calls, 2, state);
  }
});

test("accepted and idle worker outcomes are successful; retry wait is not", async () => {
  const accepted = create(async () => Response.json({ state: "ACCEPTED", attempt_id: "private-id" }));
  const acceptedResponse = await accepted(request("DELIVERY"));
  assert.equal(acceptedResponse.status, 200);
  const acceptedBody = await acceptedResponse.json();
  assert.equal(acceptedBody.state, "COMPLETED");
  assert.equal(JSON.stringify(acceptedBody).includes("private-id"), false);

  const retryWait = create(async (url) => Response.json({
    state: url.endsWith("henvalt-delivery-dispatcher") ? "IDLE" : "RETRY_WAIT",
  }));
  assert.equal((await retryWait(request("DELIVERY"))).status, 502);
});

test("unknown downstream states fail closed even with HTTP 200 and ok true", async () => {
  const handler = create(async () => Response.json({ state: "CUSTOM_STATE", ok: true }));
  const response = await handler(request("DELIVERY"));
  assert.equal(response.status, 502);
  const body = await response.text();
  assert.match(body, /"state":"UNKNOWN"/);
  assert.doesNotMatch(body, /CUSTOM_STATE/);
});

test("delivery workers must return a recognized state even when ok is true", async () => {
  const handler = create(async () => Response.json({ ok: true }));
  const response = await handler(request("DELIVERY"));
  assert.equal(response.status, 502);
  const body = await response.json();
  assert.equal(body.state, "PARTIAL_FAILURE");
  assert.equal(body.steps.delivery_dispatcher.state, "UNKNOWN");
  assert.equal(body.steps.delivery_retry_worker.state, "UNKNOWN");
});

test("recovery executor safe terminal and queued outcomes are recognized", async () => {
  for (const state of ["SKIPPED", "RETRY_SCHEDULED", "DELIVERY_REQUEST_CREATED", "DELIVERY_REQUEST_ALREADY_EXISTS"]) {
    let calls = 0;
    const handler = create(async () => {
      calls++;
      return Response.json(calls === 1
        ? { ok: true, mode: "staging_candidate_scan" }
        : { state, customer_email: "must-not-leak@example.test" });
    });
    const response = await handler(request("RECOVERY"));
    assert.equal(response.status, 200, state);
    const body = await response.json();
    assert.equal(body.state, "COMPLETED", state);
    assert.equal(body.steps.recovery_executor.state, state, state);
    assert.equal(JSON.stringify(body).includes("must-not-leak"), false);
  }
});
