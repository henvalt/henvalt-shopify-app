# HENVALT_INGEST replay entry — candidate contract

Status: candidate-only engineering specification and pure helpers. This is not an importable n8n workflow, does not modify a live workflow, and is not staging evidence.

## Fixed identities and safety

- Existing workflow: `HENVALT_INGEST`, ID `VTpfGKNtu1CSQ4Rv`.
- Inspected published version: `6368d539-708f-494a-8be8-b9601d0e8607`.
- Keep the system at exactly three workflows: `HENVALT_INGEST`, `HENVALT_RECOVERY`, and `HENVALT_DELIVERY`.
- No active workflow edits, publishing, execution, production database changes, provider sends, or new workflow creation are authorized by this candidate.

## Correct replay loader contract

The authoritative migration 008 signature is:

```sql
henvalt.load_shopify_webhook_replay_job(
  p_job_id uuid,
  p_worker_id text,
  p_lease_id uuid
)
```

The two-argument overload still exists in the staging catalog and currently also grants `service_role` EXECUTE. It does not accept a lease ID and must never be used by the replay entry. A replay entry must receive all three claim fields from the claim result and call only the three-argument lease-bound loader. The returned row includes `job_id`, `webhook_id`, `tenant_id`, `source_event_id`, `topic`, `payload`, `metadata`, `processing_status`, `webhook_processed`, `correlation_id`, and `lease_expires_at`. The loader does not return the lease ID; preserve it from the claim result.

## Envelope and trusted context

`n8n/shopify-ingest-replay-envelope-candidate.mjs` is a pure helper that accepts only the claim row and lease-bound loaded row. It requires:
- Exact job ID equality between claim and load.
- Nonblank worker ID and a UUID lease ID.
- UUID webhook and tenant IDs.
- Nonempty delivery ID and topic.
- A plain object payload.
- `metadata.ingress_hmac_verified === true`.
- A valid `*.myshopify.com` domain.
- `metadata.shopify_webhook_id === source_event_id`.
- An unexpired lease and replayable webhook state.

It reconstructs the normalizer input as `body`, `headers`, and `query`. The canonical `body.event_id` is the stored Shopify delivery ID (`source_event_id`), not `X-Shopify-Event-Id` or the payload entity `id`. The exact lease tuple and stored tenant ID are placed in a separate top-level `replay_context`, never in the Shopify payload. The normalizer candidate graph must copy only that top-level property into its output. Public Shopify webhook JSON is nested under `body`, so a caller cannot populate this top-level worker context through the webhook body.

The replay path may bypass a second external HMAC call only after the lease-fenced loader proves the durable row carries the ingress HMAC attestation. It must still resolve the shop domain through the existing tenant lookup and compare the resolved tenant ID with the stored `replay_context.tenant_id` before entering any mutation node.

## Shared processing graph

Candidate graph wiring should use the existing normalizer, event-class configuration, tenant lookup, tenant binding, classifier, and business pipeline. The dedicated Execute Workflow Trigger accepts only `job_id`, `worker_id`, and `lease_id`. The replay loader and envelope helper reconstruct trusted event context. A tenant equality guard is required before replay work reaches the common classifier.

The common classifier needs two explicit inputs:
1. Public ingress: the result from `receive_shopify_webhook_v1`, accepted only after durable webhook and active replay job IDs are confirmed.
2. Replay subflow: the validated loaded webhook and tenant-bound lease context, which sets the existing downstream `__proceed` and `__webhook_id` fields.

The replay branch must not call the public ingress RPC again, because that would enqueue/claim a second replay job. It must not continue through the old unfenced inline processing path.

## Write-boundary requirements

All 18 observed mutating operations in `n8n/shopify-ingest-replay-write-map.json` must dispatch to their matching `*_fenced` wrapper whenever replay context is present. The exact tuple `job_id + worker_id + lease_id` is the first three arguments. Every write remains sequential. A replay branch must never call the unfenced counterpart. The processed and failed webhook markers must use `mark_webhook_processed_fenced` and `mark_webhook_failed_fenced`.

The existing workflow's raw error capture must not write customer data or exception text into replay queue error fields. Replay retry reasons should remain constant and non-PII.

## Durable ingress acknowledgement

The public Shopify path must call `henvalt.receive_shopify_webhook_v1`, which verifies the raw-body HMAC, resolves the tenant, and transactionally persists the webhook and replay job. The workflow must classify the explicit RPC row and use exactly one Respond to Webhook node per request. A 200 is allowed only for:
- `accepted` / `replay_accepted` with a UUID webhook ID, UUID replay job ID, and active job state.
- `duplicate` with the webhook already `PROCESSED`.

Missing IDs, an unknown result, a terminal job, an old generic 409, or a transport failure must not be represented as durable acceptance; return 503. After the explicit response, Shopify ingress must terminate and must not continue into the old inline mutation pipeline.

`n8n/shopify-ingest-ack-classifier-candidate.mjs` implements this fail-closed decision. It is a pure classifier, not a live n8n node.

## Deferred payment reconciliation handoff — verified active recovery path

The live production function `defer_payment_webhook_reconciliation(uuid,text)` marks the webhook `FAILED`, sets `payment_reconciliation_pending=true`, and schedules `payment_reconciliation_next_at`. The active `HENVALT_RECOVERY` workflow (version `32e50bf7-4cbd-4070-bbba-f259ed17b369`) has an `Every Minute` trigger connected to `Reconcile Deferred Payment Webhooks`, which calls `henvalt.reconcile_deferred_payment_webhooks(10)`. Read-only production catalog inspection confirms that reconciler selects due FAILED rows with `payment_reconciliation_pending=true` using `FOR UPDATE SKIP LOCKED`, then marks them PROCESSED, reschedules retry, or dead-letters after 60 attempts. Therefore, a successful `defer_payment_webhook_reconciliation_fenced(...)=true` is a durable terminal handoff for the replay job, although the webhook itself remains FAILED pending its separate reconciler. The candidate replay result must expose `deferred_payment_handoff=true` only on a true fenced RPC result; the recovery worker may complete the replay job on either `mark_webhook_processed===true` or this verified handoff flag. Add isolated acceptance proving the handoff and later reconciler pickup. Do not treat a false/ambiguous RPC result as success.

## Acceptance and release boundary

Static checks cover the envelope, durable acknowledgement classifier, loader signature, write-map inventory, and no-provider route. They do not prove an n8n graph has been authored, imported, or executed. Before staging, build a complete isolated workflow JSON candidate, audit every mutation node, resolve the deferred-payment branch, and run the full replay matrix against disposable PostgreSQL with provider egress denied.

Production remains NO-GO until isolated staging proves durable ingress, replay, lease replacement, all fenced writes, terminal status, and end-to-end event-to-ledger behavior. Provider sending stays disabled.


## 2026-11-29 staging catalog audit

Read-only inspection of staging project `xidhtmrfvsgfmyltjuja` confirmed the three-argument lease-bound loader exists and returns the lease expiry, and confirmed the fenced RPC inventory in `n8n/shopify-ingest-replay-write-map.json`. The two-argument loader overload also exists in the catalog; the candidate must use only the three-argument form. The current deployed staging orchestrator v4 still exposes only RECOVERY and DELIVERY modes and does not consume `process_shopify_webhook` jobs.

This catalog inventory is not yet a node-by-node map: the n8n workflow API did not return the active HENVALT_INGEST graph during this audit. No live n8n workflow was changed or executed. The replay implementation remains blocked on a successful read of that exact active graph and a complete mapping of each mutation node to the corresponding fenced RPC.


## 2026-11-29 staging operational readiness recheck

A second read-only audit of staging project `xidhtmrfvsgfmyltjuja` confirmed:

- `henvalt.provider_send_control` has the global control row with `provider_sending_enabled=false` (`default_deny`). This is the current provider-egress safety interlock; it was not changed.
- The only active `pg_cron` jobs are Shopify privacy queue processing (every minute), privacy export acknowledgement cleanup (every 15 minutes), and privacy identifier retention (daily at 03:17 UTC). There is no database cron consumer for Shopify webhook replay, recovery scan, or delivery.
- Staging currently has one active `shopify_connections` fixture for `billing-egress.myshopify.com` with an empty scopes array. It is not evidence of a completed merchant OAuth installation.
- Current counts remain: 0 tenant memberships, 0 webhook events, 0 canonical events, 0 background jobs, 0 opportunities, and 0 delivery requests.

The n8n MCP API also failed on independent read-only calls for workflow details, workflow history, execution search, and credential listing. This confirms the blocker is not limited to one endpoint. No attempt was made to execute, modify, or publish a workflow.

**Conclusion:** staging is fail-closed for provider sends, but it is not yet integrated end-to-end. Do not infer merchant onboarding, webhook replay, or recovery readiness from the fixture connection or existing database RPCs. The active HENVALT_INGEST graph remains the required next artifact.


## 2026-11-29 lease enforcement and RPC privilege audit

A read-only catalog audit inspected the deployed staging function definitions and effective EXECUTE privileges:

- Claim, lease-bound load, fenced canonical upsert, retry, and completion functions are `SECURITY DEFINER`, pin `search_path` to an empty value, and grant EXECUTE to `service_role` only; `anon` and `authenticated` have no EXECUTE privilege.
- The three-argument loader requires a nonblank worker ID and non-null lease ID, locks the claimed job row, and requires matching job ID, worker ID, lease ID, `CLAIMED` status, and an unexpired lease before loading the webhook. It also verifies tenant ownership, Shopify source, durable ingress HMAC attestation, and allowed webhook state.
- `upsert_canonical_event_fenced` calls both tenant-for-write and webhook-for-write lease assertions before delegating to the canonical upsert.
- Retry and completion both require the same current worker/lease tuple and an unexpired lease; each returns true only when exactly one job row is changed.
- Important correction: the two-argument `load_shopify_webhook_replay_job(p_job_id,p_worker_id)` overload remains present and is also executable by `service_role`. It is not client-executable, but it is not revoked from the service role. Workflow implementation must select the three-argument overload explicitly; do not treat the two-argument overload as lease-safe.

This verifies the database-side lease fences and privilege boundary, not the n8n caller graph. No database object or privilege was modified.


## 2026-11-29 legacy write RPC exposure — staging catalog check

A follow-up read-only privilege check inspected the effective `EXECUTE` privilege for known legacy/fenced RPC pairs in staging. The unfenced legacy variants remain executable by `service_role` alongside the fenced replacements. Confirmed pairs include:

- `upsert_customer` / `upsert_customer_fenced`
- `upsert_checkout` / `upsert_checkout_fenced`
- `upsert_canonical_event` / `upsert_canonical_event_fenced`
- `mark_webhook_processed` / `mark_webhook_processed_fenced`
- `mark_webhook_failed` / `mark_webhook_failed_fenced`
- `create_recovery_sequence` / `create_recovery_sequence_fenced`
- `defer_payment_webhook_reconciliation` / `defer_payment_webhook_reconciliation_fenced`
- `post_recovery_to_ledger_and_measure_billing` / `post_recovery_to_ledger_and_measure_billing_fenced`
- `stop_recovery_after_order` / `stop_recovery_after_order_fenced`

This does not mean the legacy functions are exposed to `anon` or `authenticated`, and it does not prove any current workflow calls them. It does mean a backend caller holding the service-role credential can still invoke these non-lease-fenced write paths. Do not revoke these grants as an isolated change: existing HENVALT_RECOVERY / HENVALT_DELIVERY or other trusted service callers may still depend on them. Before tightening privileges, inventory every live caller, migrate each required caller to a fenced or otherwise explicitly authorized contract, then remove only the obsolete grants in a separately reviewed staging migration. Until that work is complete, the replay subflow must call only the `*_fenced` RPC variants and the active workflow graph must be audited for legacy calls.

No grants, database functions, workflow nodes, provider settings, or production resources were changed by this audit.


## 2026-11-29 replay claim row and already-processed recovery audit

A direct read of the deployed staging RPC definitions confirmed the claim function returns `SETOF henvalt.background_jobs`, including the job's `id`, `job_type`, `status`, `tenant_id`, `payload`, `locked_by`, `lease_id`, and `lease_expires_at`. The lease-bound loader returns the matching webhook and the current `lease_expires_at`, but intentionally does not return the lease UUID; the worker must preserve that UUID from the claim row.

The claim/load fields consumed by the pure envelope helper therefore match the actual SQL return contracts. The ingress RPC also persists `shop_domain`, `shopify_webhook_id`, `shopify_topic`, `correlation_id`, and `ingress_hmac_verified=true` into webhook metadata after the Edge Function has verified the raw-body HMAC.

**Crash-window correction:** the lease-bound loader permits a webhook in `PROCESSED` state and returns `webhook_processed=true`. This can occur if a worker successfully marks the webhook processed but crashes before completing the replay job. Treating this as a generic invalid state would strand a safely processed webhook until the replay job exhausts attempts. The helper now returns a completion-only outcome (`outcome=already_processed`) with the preserved lease tuple and deliberately no normalizer body. The eventual n8n replay branch must route this outcome directly to `complete_shopify_replay_job(job_id, worker_id, lease_id)` and must not re-run customer, checkout, canonical-event, opportunity, recovery, attribution, or delivery mutations. A mismatch between `webhook_processed` and `processing_status` remains a hard failure.

This fixes the helper-level crash-window classification and adds a dedicated Deno test. It does not prove the n8n branch is implemented; active graph integration remains blocked on a successful read of the published HENVALT_INGEST graph. No staging database, active workflow, provider setting, or production resource was changed.
