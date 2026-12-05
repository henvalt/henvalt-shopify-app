import { readFileSync, writeFileSync } from "node:fs";
import { buildRecoveryBillingCandidate } from "./shopify-recovery-billing-candidate-builder.mjs";

const fixture = JSON.parse(readFileSync("n8n/fixtures/henvalt-recovery-active-2026-11-24.sanitized.json", "utf8"));
const manifest = JSON.parse(readFileSync("n8n/shopify-recovery-replay-graph-patch.json", "utf8"));
const normalizer = readFileSync("n8n/shopify-replay-claim-normalizer-node-candidate.js", "utf8");
if (fixture.source?.active_version_id !== manifest.target.inspected_active_version) {
  throw new Error("Recovery fixture version drift; re-audit before building");
}
if (fixture.workflow?.activeVersionId !== manifest.target.inspected_active_version) {
  throw new Error("Recovery workflow version drift; re-audit before building");
}

const result = buildRecoveryBillingCandidate(fixture.workflow, manifest, normalizer, {
  deliveryWorkflowId: "00000000-0000-4000-8000-999999999998",
  candidateId: "00000000-0000-4000-8000-999999999994",
  workflowName: "HENVALT_RECOVERY_CANDIDATE_EDGE_ONLY_STAGING",
});
if (result.workflow.active !== false || result.workflow.settings?.availableInMCP !== false) {
  throw new Error("Edge-only recovery candidate must remain inactive and unavailable in MCP");
}
const deliveryCall = result.workflow.nodes.find((node) => node.name === "Call HENVALT_DELIVERY");
if (deliveryCall?.parameters?.workflowId?.value !== "00000000-0000-4000-8000-999999999998") {
  throw new Error("Recovery candidate does not target the Edge-only delivery workflow");
}
writeFileSync(
  "n8n/HENVALT_RECOVERY_CANDIDATE_EDGE_ONLY_STAGING.json",
  JSON.stringify(result.workflow, null, 2) + "\n",
);
process.stdout.write(JSON.stringify({
  ...result.audit,
  workflow_id: result.workflow.id,
  delivery_workflow_id: deliveryCall.parameters.workflowId.value,
  active: result.workflow.active,
  available_in_mcp: result.workflow.settings.availableInMCP,
}) + "\n");
