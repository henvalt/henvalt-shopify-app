const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const ACCEPTED = new Set(["accepted", "replay_accepted"]);
const result = (http_status, outcome, reason = null) => ({ http_status, outcome, acknowledged: http_status === 200, reason });

/** Fail-closed classifier for the durable receive_shopify_webhook_v1 RPC row. */
export function classifyShopifyIngressAck(row) {
  if (!row || typeof row !== "object" || Array.isArray(row)) return result(503, "unavailable", "missing_rpc_result");
  const status = String(row.status ?? row.result ?? "").toLowerCase();
  if (status === "duplicate") {
    return row.webhook_processed === true || String(row.processing_status ?? "").toUpperCase() === "PROCESSED"
      ? result(200, "duplicate_processed")
      : result(503, "unavailable", "duplicate_not_terminal");
  }
  if (ACCEPTED.has(status)) {
    const webhookId = String(row.webhook_id ?? "");
    const jobId = String(row.replay_job_id ?? row.job_id ?? "");
    const jobState = String(row.job_status ?? row.replay_job_status ?? "").toUpperCase();
    if (!UUID.test(webhookId) || !UUID.test(jobId)) return result(503, "unavailable", "durable_ids_missing");
    if (!["QUEUED", "PENDING", "CLAIMED", "PROCESSING"].includes(jobState)) return result(503, "unavailable", "replay_job_not_active");
    return result(200, status);
  }
  if (status === "invalid_hmac") return result(401, "invalid_hmac", "signature_rejected");
  if (status === "unknown_tenant") return result(404, "unknown_tenant", "tenant_not_found");
  if (status === "malformed_event") return result(422, "malformed_event", "event_rejected");
  return result(503, "unavailable", "durable_ack_not_confirmed");
}
