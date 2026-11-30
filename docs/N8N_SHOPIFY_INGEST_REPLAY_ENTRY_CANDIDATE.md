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

The common classifier receives the replay subflow's validated loaded webhook and tenant-bound lease context, which sets the existing downstream `__proceed` and `__webhook_id` fields. Public ingress acknowledgement is not an n8n workflow responsibility in the current deployed architecture.

The replay branch must not call either public ingress RPC, because that would enqueue/claim a second replay job. It must not continue through the old unfenced inline processing path.

## Write-boundary requirements

All 18 observed mutating operations in `n8n/shopify-ingest-replay-write-map.json` must dispatch to their matching `*_fenced` wrapper whenever replay context is present. The exact tuple `job_id + worker_id + lease_id` is the first three arguments. Every write remains sequential. A replay branch must never call the unfenced counterpart. The processed and failed webhook markers must use `mark_webhook_processed_fenced` and `mark_webhook_failed_fenced`.

The existing workflow's raw error capture must not write customer data or exception text into replay queue error fields. Replay retry reasons should remain constant and non-PII.

## Durable ingress acknowledgement — deployed Edge Function contract

The current deployed public Shopify ingress is the Supabase Edge Function `henvalt-shopify-webhook-ingress` (version 4), reached through the configured staging ingress host. It validates the Shopify headers, reads the bounded raw request body, verifies `x-shopify-hmac-sha256` with `SHOPIFY_API_SECRET`, parses the payload, and calls:

```sql
henvalt.receive_shopify_webhook_edge_verified_v1(
  p_shop_domain text,
  p_topic text,
  p_delivery_id text,
  p_raw_body_base64 text,
  p_payload jsonb,
  p_metadata jsonb
)
```

Read-only staging catalog inspection confirms the exact result columns: `http_status`, `result_status`, `tenant_id`, `webhook_id`, `replay_job_id`, `replay_job_status`, `is_duplicate`, `should_process`, `processing_status`, and `correlation_id`. The Edge Function returns 200 only after confirming a durable webhook ID and active replay-job ID, or a terminal `PROCESSED` duplicate. It does not pass the HMAC to the RPC; the RPC is explicitly edge-verified and validates the raw-body/payload consistency before storing the durable attestation.

**Important boundary:** the public Shopify HTTP ingress is not owned by `HENVALT_INGEST`. The n8n workflow is a background worker that consumes durable `process_shopify_webhook` jobs. Do not add a second public webhook receiver to n8n and do not call either ingress RPC from the replay subflow, which would risk enqueueing another job. The pure acknowledgement classifier remains a regression-testable contract helper for the deployed RPC response shape, not a public n8n webhook node.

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


## 2026-11-30 deployed ingress contract correction

A read-only inspection of the deployed staging Edge Function v4 and PostgreSQL function definitions found that the active ingress path calls `henvalt.receive_shopify_webhook_edge_verified_v1(text,text,text,text,jsonb,jsonb)`, not the legacy HMAC-verifying `receive_shopify_webhook_v1` overload. The Edge Function verifies the raw-body HMAC before calling the edge-verified RPC. The candidate manifest and this document now reflect that actual boundary: public ingress remains outside n8n; `HENVALT_INGEST` only processes durable background jobs. No deployed function, database object, workflow, or provider setting was changed.
