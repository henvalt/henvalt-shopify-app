# Shopify ingress production cross-check — 2026-12-12

Status: read-only production verification and candidate planning note. No production changes.

## Executive result

The repository contains a replay-entry design note that describes a lease-fenced replay API. The live production catalog does **not** currently contain that API. The trusted receipt endpoint cannot be implemented safely by assuming those functions exist.

Keep PR #59 draft and keep the candidate Worker undeployed. Do not add a guessed replay job type or claim the existing n8n consumer is verified.

## Verified production catalog

Project: `ocyplckdojdubyrsxcxa`

### Shopify connection and webhook schema

- `henvalt.shopify_connections` has `id`, `tenant_id`, `shop_domain`, nullable `shopify_shop_id`, `active`, token secret references, scopes, and token refresh state.
- `shopify_connections.shop_domain` is globally unique.
- `(tenant_id, shopify_shop_id)` is unique, but nullable shop IDs are still allowed.
- `henvalt.webhook_events` has `id`, `tenant_id`, `source`, `source_event_id`, `topic`, `idempotency_key`, `payload`, `received_at`, `processed_at`, `processing_status`, and `metadata`.
- `webhook_events` has no `shopify_connection_id` column or FK.
- Current webhook uniqueness is tenant-scoped: `(tenant_id, idempotency_key)` and `(tenant_id, source, source_event_id)`. That is not the required connection-scoped Shopify delivery key.

### Functions that are actually present

- `henvalt.ingest_raw_webhook_v2(uuid,text,text,text,text,jsonb,jsonb)`
- `henvalt.resolve_shopify_tenant(text)`
- `henvalt.verify_shopify_webhook_hmac(text,text)`
- `henvalt.mark_webhook_processed(uuid)`
- `henvalt.mark_webhook_failed(uuid,text)`
- `henvalt.defer_payment_webhook_reconciliation(uuid,text)`
- `henvalt.reconcile_deferred_payment_webhooks(integer)`

The current catalog does **not** contain any of these names:

- `receive_shopify_webhook_v1`
- `load_shopify_webhook_replay_job`
- `claim_shopify_webhook_replay_job`
- `mark_webhook_processed_fenced`
- `mark_webhook_failed_fenced`
- `defer_payment_webhook_reconciliation_fenced`

The production migration ledger's latest version is `20261114174204`. The only Shopify webhook/replay-related migration names found in the ledger are the 2026-10-14 HMAC and replay-safe ingest migrations, plus the later payment reconciliation and consent-source migrations. There is no production migration corresponding to the replay loader / fenced-write contract described below.

### Existing function behavior relevant to the boundary

- `resolve_shopify_tenant(text)` resolves an active tenant by shop domain with `LIMIT 1`; it does not return a connection ID or assert exactly one connection.
- `ingest_raw_webhook_v2` accepts a caller-supplied tenant ID and caller-supplied metadata. It can reclaim/reprocess a prior tenant-scoped row and does not atomically enqueue a replay job.
- `verify_shopify_webhook_hmac(text,text)` uses the Vault secret named `henvalt_shopify_app_secret` and verifies a base64 raw body. It is callable by `service_role`; it does not resolve a connection.
- The current non-fenced webhook markers exist, but the lease-fenced variants do not.

These existing functions are not a substitute for the proposed trusted receipt transaction.

## Queue facts

- `henvalt.background_jobs` has `tenant_id`, `job_type`, JSON payload, enum status, retry/lock fields, correlation ID, and tenant/idempotency uniqueness.
- `henvalt.claim_next_job(text,text[])` supports filtering by job type.
- The inspected production data has shown only `execute_intervention` and `HENVALT_TEST_JOB` job types. Data observation alone does not establish every type a consumer supports.
- The n8n MCP read for workflow ID `VTpfGKNtu1CSQ4Rv` and its version history failed internally during this cross-check. The repository documentation identifies that ID as `HENVALT_INGEST`, but the live graph and queue consumer have not been independently retrieved in this run.

## Generic background queue contract — direct production catalog inspection

A second read-only catalog pass inspected the live `background_jobs` table and queue RPC definitions:

- `background_jobs.job_type` is plain `text`; there is no database enum or check constraint enumerating supported job types.
- `background_jobs.status` uses `henvalt.job_status`: `QUEUED`, `CLAIMED`, `RUNNING`, `RETRY_WAIT`, `SUCCEEDED`, `DEAD_LETTER`.
- `henvalt.claim_next_job(p_worker_id text, p_job_types text[] DEFAULT NULL)` claims one due row from `QUEUED` / `RETRY_WAIT`, optionally filtered by exact `job_type = ANY(p_job_types)`, ordered by priority/creation, using `FOR UPDATE SKIP LOCKED`, and changes the row to `CLAIMED`.
- `henvalt.complete_job(p_job_id uuid,p_worker_id text)` completes only a row in `CLAIMED` / `RUNNING` owned by the supplied worker.
- `henvalt.retry_job(p_job_id uuid,p_worker_id text,p_error text,p_delay_seconds integer)` moves an owned claimed/running row to `RETRY_WAIT` or `DEAD_LETTER` based on attempts.
- Current observed job rows are only `execute_intervention` and `HENVALT_TEST_JOB`, both `SUCCEEDED`. This is a snapshot, not a complete supported-type registry.
- A fresh catalog search for function names containing `replay` or `shopify_webhook` returned only `verify_shopify_webhook_hmac(text,text)`; no replay claim/load/fenced-write function exists.
- The migration ledger query found the HMAC and replay-safe ingest migrations, but no migration name matching replay or 008.

This confirms a generic queue primitive exists, but it does **not** establish a Shopify replay job type, its payload schema, the consumer's `p_job_types` filter, or whether the live recovery workflow calls `claim_next_job`, `complete_job`, and `retry_job` with this contract. Do not enqueue a new job type until the published consumer graph is retrieved and audited. The Worker’s accepted-state allowlist includes `CLAIMED`, which is a real status produced by the generic claim RPC; this does not by itself prove a replay job was committed or will be consumed.

## Live OAuth webhook destination cross-check

A read-only fetch of the deployed Supabase Edge Function `henvalt-shopify-oauth` confirmed active version 28 currently registers Shopify webhook subscriptions to:

`https://henvalt-clean-ingress-v1.chmuhammadrehan18.workers.dev/shopify/webhooks`

The deployed callback uses that URI in its `webhookSubscriptionCreate` mutation and verifies subscriptions against the same URI. This is not the candidate trusted-ingress Worker contract on PR #59. Therefore, the candidate Worker hardening is not yet on the OAuth registration path; existing and newly completed OAuth installs continue to point at the legacy-named Worker until a separately reviewed callback cutover is prepared.

This read is source inspection only. It did not call Shopify, alter subscriptions, change the deployed Edge Function, or deploy a Worker. Do not change the callback destination until the trusted receipt endpoint, durable RPC, queue consumer, connection repair, and end-to-end tests are ready together.

## Repository contract mismatch — additional search result

The candidate note `docs/N8N_SHOPIFY_INGEST_REPLAY_ENTRY_CANDIDATE.md` calls `henvalt.load_shopify_webhook_replay_job(uuid,text,uuid)` the “authoritative migration 008” signature. A fresh targeted GitHub code-search pass on the default branch searched for:

- `load_shopify_webhook_replay_job`
- `mark_webhook_processed_fenced`
- `receive_shopify_webhook_v1`
- `shopify_ingress_receipt`
- migration / replay / 008 terms

The indexed results surfaced only the replay design document and candidate JSON references for the loader and fenced functions. No SQL migration definition or trusted receipt implementation surfaced in those targeted results. This is corroborating repository-search evidence, **not** proof that no unindexed file or historical branch contains the migration. The production catalog and migration ledger remain the authoritative deployment evidence, and they confirm the functions are absent.

Before implementing or importing the replay entry, locate the original SQL from its historical branch/commit or author a new, correctly versioned migration after inspecting live prerequisites. Do not call the loader “authoritative” until its source migration and deployment status are proven.

## Recovered historical replay migrations and current candidate-chain reconciliation

A branch-history inspection located the original replay implementation that was not present on `main`:

- PR #15 / branch `feat/shopify-connection-scoped-ingress` contains migrations `202611210005` through `202611210011`: atomic replay enqueue, lease-bound loader, one-round-trip ingress, replay lease claim/load/complete/retry, transaction-local fenced business writes, complete-ingest mutation fencing, and lease heartbeat.
- PR #48 / branch `safety/per-connection-webhook-capability-2026-12-05` adds the per-connection/per-topic ingress capability and exact connection binding.
- PR #50 / branch `safety/shopify-webhook-payload-replay-fencing-2026-12-05` extends the capability receipt with raw-body SHA-256 fingerprinting, transaction advisory locking, changed-delivery-ID replay convergence, and conflict/tombstone behavior.
- PR #50's exact head `3bb35dccc0133c39f373cf378c1ff04903745228` has successful CI runs: HENVALT safety/pixel-consent (run 47496416345), Shopify static/OAuth validation and billing-lock safety (run 47496416423; deployment job skipped), and capability contract plus PostgreSQL 17 acceptance (run 47496416427). The safety run also generated and statically validated offline no-send workflow candidate exports and applied the replay migration chain to disposable PostgreSQL 17.

This resolves the source-history question, but not deployment readiness. The replay migration chain is still absent from the production migration ledger/catalog, and the candidate branches remain draft. Their PostgreSQL tests use disposable synthetic fixtures, not a faithful production-schema clone.

### Integration gaps found while reconciling the candidate branches

1. **Ingress implementation has moved beyond the generic replay manifest.** PR #50's staging route is `/shopify/webhooks/{64-hex-topic-capability}`; `cloudflare/staging-supabase-ingress-worker.js` extracts the capability and forwards it to the Edge Function as `x-henvalt-ingress-capability`. The Edge handler verifies raw-body HMAC and calls `receive_shopify_webhook_capability_v1`. This is the current staging candidate receipt path.
2. **The offline HENVALT_INGEST builder is stale relative to that receipt path.** `n8n/shopify-ingest-candidate-builder.mjs` still rewires its public ingress node to `receive_shopify_webhook_v1` and reconstructs HMAC/tenant fields for the generic RPC. It does not use `receive_shopify_webhook_capability_v1`. Do not import or activate that generated graph as-is. The intended architecture needs a private replay-only HENVALT_INGEST entry behind the capability Edge Function, with no second public Shopify ingress path.
3. **The recovery graph candidate is not a current live workflow export.** Its manifest/builder is based on a sanitized November 21/24 recovery snapshot (version `3fd9fca9-a83f-4c2a-8618-24496a695eb8`). The more recent read-only production check in this workstream recorded active `HENVALT_RECOVERY` version `32e50bf7-4cbd-4070-bbba-f259ed17b369`. The candidate patch must be rebased on a fresh owner-exported active graph before it can be runtime-tested or imported.
4. **Production OAuth remains on the legacy destination.** The deployed OAuth callback version 28 still registers the shared `henvalt-clean-ingress-v1` Worker URL. PR #48/#50 intentionally gate per-topic capabilities to staging; they do not cut over production OAuth or production Worker routing.
5. **PR #59's generic trusted-receipt Worker is not the same implementation as PR #48/#50's per-topic capability route.** Keep PR #59 undeployed; do not combine the two by simply changing a URL. The final design should select one receipt boundary and use the matching OAuth route, Worker path parser, Edge Function contract, and database RPC as one tested unit.

### Corrected production-schema review and lineage logic finding

A second inspection against the exact PR #50 head corrected the earlier trigger-column finding:

- Production `henvalt.orders` does not have `source_event_id`.
- The actual PR #50 migration `202611260009_enforce_shopify_connection_parent_lineage.sql` does **not** include `source_event_id` in the `orders` trigger's `UPDATE OF` list. It uses `shopify_connection_id, metadata, customer_id, checkout_id`, which match the production order model after the preceding additive connection-column migration.
- The earlier statement that this exact PR #50 migration would fail because of an `orders.source_event_id` trigger reference was incorrect and is superseded by this check.

A genuine lineage-validation defect was found and corrected in the PR #50 candidate branch:

- The trigger function queried multiple parents (canonical event, customer, checkout, opportunity/intervention, delivery request) using the same `v_parent_connection_id` variable.
- Before the correction, a later parent lookup could overwrite an earlier parent's connection ID before the earlier ID had been reconciled into `v_connection_id`. This could permit inconsistent store lineage across two parent references when no explicit connection ID had already been supplied.
- Commit `1c3594334cb4c6099433067576c5dfb5a1a6ceea` now compares each parent against the accumulated connection identity immediately and carries that identity forward before looking up the next parent.
- Commit `afe1a200c633e6407be18bf399b2c4a89d73738c` adds static regression assertions for all parent comparisons and confirms the order trigger references only columns in the production order model.
- Verification on PR #50 head `4483d9f1d07d3caadd49a887a0ad62a6719e7413`: connection-scope contract passed; PostgreSQL 17 identity/lineage acceptance passed; capability contract and PostgreSQL 17 capability acceptance passed; Shopify static validation and OAuth owner-claim concurrency passed. The separate HENVALT safety/interlock and billing-lock jobs were still running at the last check. The Shopify deploy job was skipped. This verifies the tested lineage path in disposable PostgreSQL, not production deployment or the full migration chain.

The production catalog still confirms that the eleven connection-scope columns introduced by migrations `202611260005`–`202611260008` are absent from production. This is expected before deployment and means none of the downstream connection-scoped functions/triggers can be treated as live.

Positive prerequisites verified against production:
- The replay enqueue migration's base columns exist on `background_jobs` and `webhook_events`.
- `background_jobs(tenant_id,idempotency_key)` and `webhook_events(tenant_id,source_event_id)` unique constraints exist.
- The production `henvalt.job_status` enum matches the six values expected by the replay candidate.
- The underlying `ingest_raw_webhook_v2(uuid,text,text,text,text,jsonb,jsonb)`, `resolve_shopify_tenant(text)`, and `verify_shopify_webhook_hmac(text,text)` functions exist.
- Replay-specific enqueue/claim/load/fenced-write/capability functions remain absent from production.

### Current exact status

- Historical replay SQL source recovered: yes.
- Candidate replay SQL / per-connection capability / signed-body fingerprint tests: CI passed on the cited PR #50 head.
- Production migration application: no.
- Production Edge Function or Worker deployment: no.
- Production OAuth webhook destination cutover: no.
- Current active n8n graphs freshly exported and replay nodes runtime-tested: no.
- Candidate graph builder aligned to the capability Edge Function: no.
- Provider sending during ingress/replay acceptance: remains disabled.

## Safe next implementation sequence

1. Retrieve the actual active `HENVALT_INGEST` published graph and its queue trigger/consumer using the n8n connection. If the connector remains unavailable, obtain an exported workflow JSON through the owner; do not replace it with a guessed graph.
2. Identify the exact existing job claim and completion contract used by that consumer. Decide whether Shopify replay is a new supported job type or a separate durable inbox path. Do not infer from current data alone.
3. Reconcile the missing migration 008 / replay loader discrepancy. Locate the original SQL and prove its checksum/version and prerequisites, or design a new versioned migration against the live schema.
4. Design one atomic database transaction that resolves exactly one active connection, requires canonical shop domain and non-null Shopify shop ID, stores immutable raw-body HMAC attestation, inserts the connection-pinned webhook receipt, and creates the job/inbox item the verified consumer actually handles.
5. Add composite tenant/connection integrity and connection-scoped delivery uniqueness. Do not backfill old rows from un-attested metadata.
6. Build the Edge Function only against the final RPC contract; test raw bytes, HMAC, Worker authentication, replay/duplicate races, and rollback when enqueue fails.
7. Update the existing `HENVALT_INGEST` workflow only after its exact active graph and all mutation nodes are available for review. Preserve the three-workflow architecture.
8. Run isolated PostgreSQL and n8n acceptance tests with provider egress denied. Keep the candidate Worker fail-closed until all stages pass.

## Release boundary

Candidate-only. No production SQL, migrations, Edge Function deployment, Worker deployment, secrets, webhook registration, n8n edits/publication/execution, provider requests, customer messages, or billing actions were performed.
