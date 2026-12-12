# Shopify trusted ingress contract — candidate only

Status: implementation specification + Worker candidate. Not deployed. The receipt endpoint described below does not yet exist in production.

## Why the legacy path is blocked

Read-only production inspection on 2026-12-12 established:

- `henvalt.shopify_connections` has 4 rows across 3 tenants; all 4 are marked active.
- 3 of the 4 rows have a NULL/empty `shopify_shop_id`.
- 1 of the 4 rows has a shop domain that does not match the canonical `*.myshopify.com` hostname pattern.
- `shopify_connections.shop_domain` has a global UNIQUE constraint, which is useful for exact domain-to-connection resolution but does not fix malformed or incomplete connection identity.
- The live `resolve_shopify_tenant(text)` function resolves only a tenant by active domain and uses `LIMIT 1`; it does not return a connection ID or enforce a one-row assertion.
- The live `ingest_raw_webhook_v2` accepts a caller-supplied tenant ID and metadata. It does not itself verify Shopify HMAC or resolve a connection.
- The live database has no `receive_shopify_webhook_v1` function.
- The repository's old Worker falls back from `X-Shopify-Webhook-Id` to `X-Shopify-Event-Id` and forwards directly to n8n. That is not a trusted durable receipt boundary.

The 3 incomplete connection IDs and the malformed domain must be reconciled through a verified OAuth identity refresh / controlled owner review before the corresponding stores can receive webhooks through the new path. Do not infer or fill Shopify shop IDs from arbitrary event payload IDs.

## Candidate Worker change

`cloudflare/worker.js` on branch `candidate/shopify-ingress-connection-pin-2026-12-12` now:

1. Requires `X-Shopify-Webhook-Id`; it never falls back to `X-Shopify-Event-Id`.
2. Requires a canonical `*.myshopify.com` domain and topic.
3. Verifies the HMAC over the raw request bytes.
4. Requires `SHOPIFY_INGRESS_RECEIPT_URL` and `SHOPIFY_INGRESS_RECEIPT_TOKEN`.
5. Sends the raw bytes and a strict header allowlist only to that trusted receipt endpoint.
6. Does not call `N8N_INGEST_URL` as a fallback.
7. Requires a valid webhook UUID plus a valid replay-job UUID and a nonterminal job state for `accepted` / `replay_accepted`; a `duplicate` is acknowledged only when the webhook is explicitly `PROCESSED`. The live `henvalt.job_status` enum currently defines `QUEUED`, `CLAIMED`, `RUNNING`, `RETRY_WAIT`, `SUCCEEDED`, and `DEAD_LETTER`; only the first four are accepted as active replay states.

This candidate deliberately fails closed with 503 while the trusted receipt endpoint is absent. It is not a drop-in production release until the receipt endpoint is implemented, reviewed, and integration-tested.

## Required receipt endpoint contract

Implement a Supabase Edge Function (or equivalently isolated trusted service) named `henvalt-shopify-ingress-receipt`. It must:

- Accept POST only and enforce a strict body-size limit.
- Authenticate the Worker using a dedicated secret distinct from the Shopify app secret. Never expose the secret to n8n, the browser, or a merchant.
- Read the exact raw request bytes and independently verify `X-Shopify-Hmac-Sha256` using the stored Shopify app secret before parsing JSON.
- Require `X-Shopify-Shop-Domain`, `X-Shopify-Topic`, and `X-Shopify-Webhook-Id`. Reject missing values; never accept a client-provided tenant ID or connection ID.
- Resolve exactly one active `shopify_connections` row by normalized exact shop domain. The global unique constraint is a starting point, not a reason to use `LIMIT 1`: explicitly reject zero or multiple matches.
- Require that the matched connection has a valid canonical domain and a populated `shopify_shop_id`. If not, return a non-2xx fail-closed response and create no webhook row or replay job.
- Bind both `connection_id` and `tenant_id` from that matched row. The caller cannot choose either.
- Call one transactionally atomic database RPC that verifies the HMAC (or receives a verifiable server-authored verification result), resolves the same connection, inserts the webhook receipt, and creates the replay/background job. Do not split receipt persistence and job creation across independent commits.
- Persist a server-authored immutable attestation containing at least: connection ID, normalized shop domain, Shopify delivery ID, topic, raw-body SHA-256, HMAC verification timestamp, and ingress contract version. Do not merge caller-supplied metadata over these fields.
- Enforce idempotency by exact `(shopify_connection_id, delivery_id)`, not event ID, payload entity ID, tenant-only identity, or an untrusted idempotency key.
- Return JSON only after commit. For `accepted` / `replay_accepted`, return `{status, webhook_id: "<uuid>", replay_job_id: "<uuid>", replay_job_state: "QUEUED" | "CLAIMED" | "RUNNING" | "RETRY_WAIT"}`. The Worker rejects missing/malformed IDs and any other job state. For `duplicate`, return `{status: "duplicate", webhook_id: "<uuid>", webhook_status: "PROCESSED"}` only when the existing receipt matches the exact connection ID and delivery ID and the webhook is already processed. The Worker rejects duplicate acknowledgements for every other webhook state.
- Return non-2xx for any ambiguity, mismatch, missing prerequisite, transaction failure, or unavailable dependency. Never acknowledge a receipt that did not commit.

## Database work still required

The RPC and migration are not implemented yet. They must be built against the actual production catalog, with a transaction-level test harness, and should:

1. Add `shopify_connection_id` to `webhook_events` with a composite FK tying `(tenant_id, shopify_connection_id)` to a unique pair on `shopify_connections`.
2. Add a unique key for `(shopify_connection_id, source_event_id)` where source is Shopify, after resolving any existing duplicate conflicts explicitly.
3. Add `receive_shopify_webhook_v1` with no tenant/connection input from the caller. Resolve exact connection by normalized domain and require active status + valid populated Shopify shop ID.
4. Store the raw body hash and immutable server-authored ingress attestation. Avoid trusting metadata keys supplied by the caller.
5. Insert the replay/background job in the same transaction as the receipt.
6. Restrict execution to the trusted service identity; revoke public, anon, and authenticated execution. Audit all alternate ingestion RPCs and close any bypass.
7. Update n8n to consume only durable replay jobs / receipts. It must not independently resolve a tenant from a domain and write Shopify rows through the legacy tenant-only RPC.
8. Add a controlled repair path for existing OAuth connections with missing Shopify shop IDs or invalid domains. No guessed backfill.

## Required tests before considering rollout

- Valid HMAC + one exact active connection => one receipt and one replay job, committed atomically.
- Invalid HMAC => zero receipts, zero jobs.
- Unknown domain, inactive connection, malformed domain, NULL shop ID, or ambiguous connection => zero receipts, zero jobs.
- Event ID present but delivery ID missing => reject.
- Duplicate delivery ID on same connection => one receipt/job; stable duplicate response.
- Same delivery ID on a different connection => never collapse into the first connection's receipt.
- Concurrent duplicate deliveries => exactly one receipt and one job.
- Receipt insert succeeds but job insert fails => transaction rollback; zero durable receipt.
- Caller-supplied tenant ID, connection ID, metadata attestation, or alternate domain cannot override server-resolved identity.
- Worker receives `accepted` / `replay_accepted` only with valid webhook + replay-job UUIDs and an active `job_status` enum value (`QUEUED`, `CLAIMED`, `RUNNING`, `RETRY_WAIT`).\n- Worker receives `duplicate` only when the durable webhook state is explicitly `PROCESSED`.\n- Missing replay-job IDs, malformed IDs, terminal job states (`SUCCEEDED`, `DEAD_LETTER`), and unprocessed duplicates return 503.
- Worker must never call legacy n8n ingress, even when the receipt endpoint is unavailable.

## Release boundary

This branch is candidate-only. Do not deploy the Worker, set the new secrets, deploy an Edge Function, apply migrations, activate compliance webhooks, or run live Shopify webhook tests until the endpoint, database RPC, connection repair, n8n cutover, and CI tests have all passed review. The existing live Worker and n8n workflow have not been verified in this session.


## Additional queue compatibility check

A read-only production check of `henvalt.background_jobs` found only two job types in the current data: `execute_intervention` and `HENVALT_TEST_JOB`. This does not prove the enum or consumer cannot support a new job type, but it means there is no observed production evidence that a Shopify webhook replay job is currently consumed. The n8n workflow search endpoint also failed during this inspection, so the active `HENVALT_INGEST` graph and its queue consumer could not be verified.

Do not enqueue a guessed job type. Before implementing the receipt RPC, inspect the actual workflow consumer and its supported job contract, then add the new job type and consumer together with an integration test proving exactly-once durable receipt-to-processing handoff.
