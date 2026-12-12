# Shopify customer-redaction ownership and retention matrix

Status: read-only schema inventory and engineering plan. This document is not an erasure implementation and does not authorize applying any migration.

## Safety boundary

A Shopify `customers/redact` request must be scoped to the verified `shopify_connection_id` pinned on the privacy receipt. Tenant ID, email, payload JSON, or customer ID alone are not sufficient to authorize a cross-table update.

The candidate privacy queue now explicitly finalizes both `customers/redact` and `shop/redact` as `REVIEW_REQUIRED` without calling any redaction function. Keep both topics fail-closed until connection-scoped erasure transactions and populated two-store tests are complete.

## Direct connection-owned roots

Every root lookup must include both `tenant_id` and the pinned connection UUID.

| Table | Customer linkage | Proposed treatment |
|---|---|---|
| `customers` | Exact `shopify_customer_id` | Delete after all dependent PII has been classified; FK sets several root references NULL and cascades conversations/tokens. |
| `checkouts` | `customer_id`; email only as ambiguity signal | Preserve checkout/business evidence if required; null customer/email/session/checkout token and clear unneeded metadata. |
| `orders` | `customer_id` or scoped checkout ID | Preserve financial record; null customer/session/tracking token and remove customer PII from metadata. |
| `sessions` | `customer_id` or scoped checkout session reference | Preserve only if needed; clear customer ID and metadata, delete session aliases through the scoped session FK. |
| `opportunities` | `customer_id` or scoped checkout ID | Preserve recovery/accounting linkage where required; customer FK sets customer ID NULL; clear PII metadata. |
| `recovery_sequences` | Scoped opportunity ID | Preserve minimal lifecycle/accounting evidence; connection-scoped only. |
| `recovery_interventions` | Scoped opportunity + recovery sequence | Keep only if operational history requires it; redact recipient reference and any PII-bearing fields. |
| `delivery_requests` | Scoped intervention and optional opportunity | Keep minimal delivery/billing evidence; redact recipient reference, tracking token, message reference where policy permits. |
| `delivery_attempts` | Scoped delivery request | Clear provider response; preserve non-PII delivery/accounting facts. |
| `canonical_events` | Exact Shopify customer reference | Remove or sanitize payload/metadata and email; retain non-PII event facts only if needed. |
| `webhook_events` | Pinned connection + exact customer ID in signed payload | Sanitize payload/metadata; do not use email-only tenant-wide matching. |
| `pixel_keys` | Connection-owned, not customer-owned | Not part of customer erasure; belongs to shop-redact teardown. |

## Dependent records and restrictive constraints

The live staging FK graph shows these behaviors:

| Dependent table | Parent relationship | Constraint behavior | Required handling |
|---|---|---|---|
| `customer_conversations` | customer, delivery request, opportunity, intervention, recovery sequence | CASCADE from each listed parent | Delete only when every relationship resolves to the same connection; otherwise manual review. |
| `conversation_messages` | conversation + provider event | CASCADE | Delete with scoped conversation; ensure provider-event relationship is also scoped. |
| `unsubscribe_tokens` | customer | CASCADE | Delete with exact customer. |
| `messages` | intervention + tracking token | CASCADE from intervention; token FK SET NULL | Delete or redact body/recipient with scoped intervention. |
| `tracking_tokens` | intervention | CASCADE | Delete for scoped intervention. |
| `provider_events` | delivery request + tenant | SET NULL | Clear recipient email, payload, and processing result for scoped delivery request; do not match by email alone. |
| `delivery_generation_incidents` | delivery request, intervention, provider event | RESTRICT | Must be explicitly redacted or removed before deleting restricted parents. Details may contain PII. |
| `delivery_retry_commands` | delivery request + intervention | RESTRICT | Cancel/remove scoped retry commands before deleting parents; prevent a retry from re-sending after erasure. |
| `delivery_retry_jobs` | delivery request, intervention, composite retry-command key, background job | RESTRICT | Cancel/remove scoped retry jobs and safely handle the linked background job. |
| `email_usage_reservations` | delivery request | CASCADE | Preserve or release according to billing policy; avoid deleting usage evidence accidentally. |
| `email_usage_measurements` | delivery attempt | RESTRICT | Preserve non-PII usage/cost evidence or explicitly anonymize before deleting an attempt. |
| `email_usage_reservation_events` | reservation FK (RESTRICT); also has a denormalized delivery request ID | RESTRICT on reservation | Preserve billing evidence only after reviewing/redacting PII-bearing reason and the denormalized request reference. |
| `session_aliases` | composite tenant + session reference | CASCADE | Delete aliases only for scoped session references. |
| `order_attributions` | order (CASCADE), opportunity/intervention/recovery (SET NULL) | Mixed | Preserve attribution facts only if they contain no personal data; clear metadata and tracking-related flags if needed. |
| `revenue_ledger` | order/opportunity/recovery/attribution | SET NULL | Preserve accounting amounts and currency; clear personal metadata and detach customer-linked references. |

## Tenant-only tables: do not sweep by email

These tables do not provide a direct Shopify connection FK in the current schema:
- `processing_errors`: entity ID, error code/message, payload
- `background_jobs`: job payload, retry state, last error, lease data
- `audit_log`: entity ID, actor reference, payload
- `email_suppressions`: customer ID can be set NULL; normalized email remains
- tenant billing, provider configuration, sending identity, and membership records

For these records:
1. Do not delete or mutate by tenant ID + email alone.
2. Resolve an exact scoped entity ID first, or require manual review.
3. Cancel a job only when its durable job/relationship identifiers prove it belongs to the customer and it cannot cause a later send.
4. Preserve billing/audit evidence under an explicit retention policy while removing personal identifiers.
5. Decide suppression behavior separately: blindly deleting a suppression can re-enable unwanted messages; retaining a raw email can conflict with erasure obligations. A purpose-limited, non-reversible suppression representation needs a documented policy and matching send-time lookup.

## Required transaction sequence (not yet implemented)

1. Lock the privacy request row; verify topic, current lease token, and unexpired lease.
2. Lock and revalidate the pinned connection UUID against tenant, domain, and signed shop ID.
3. Resolve the exact customer UUID using `tenant_id + shopify_connection_id + shopify_customer_id`. Never widen the root set with a tenant-wide email OR.
4. Build explicit arrays of scoped checkout, order, session, opportunity, recovery, intervention, delivery, attempt, provider, and event IDs.
5. Detect mixed-store or orphaned dependent references before any write. If one is found, return `REVIEW_REQUIRED` with zero mutations.
6. Cancel scoped retry jobs/commands and prevent new work from being enqueued for the affected customer during erasure.
7. Apply the reviewed deletion/anonymization policy to each dependent table in FK-safe order. Preserve required billing evidence.
8. Verify postconditions: no customer PII remains in the scoped tables; Store B rows are unchanged; no pending retry can send.
9. Finalize the request under the same lease. Any failed postcondition rolls back the transaction.

## Required tests before implementation can be called safe

- Same email in Store A and Store B, distinct Shopify customer IDs.
- Customer A redaction affects only Store A's exact root IDs and dependent records.
- A deliberately cross-linked conversation, retry job, incident, or ledger row causes manual review and zero writes.
- Retry command/job cannot send after customer erasure begins.
- Usage measurement and revenue ledger retention policy is verified.
- Replayed webhook and expired/wrong lease are idempotent and cause zero writes.
- All postconditions are checked inside the transaction before marking the request complete.

## Current state

### Candidate migration prerequisites verified against production schema on 2026-12-12

The live production catalog was inspected read-only. The current candidate chain is not self-contained and must not be applied:

- `shopify_privacy_requests.signed_payload_hash` is absent, but migration 001's replacement receipt RPC reads and writes it.
- `shopify_privacy_requests.lease_token` and `lease_expires_at` are absent, and the candidate queue's required `claim_shopify_privacy_request` / `finish_shopify_privacy_request` functions are not present in the live schema.
- The connection-scoped exporter expects `shopify_connection_id` on customers, checkouts, orders, sessions, opportunities, recovery sequences, recovery interventions, delivery requests, delivery attempts, canonical events, and webhook events. These pins are not present in the live schema inspected.
- `delivery_generation_incidents`, `delivery_retry_commands`, and `delivery_retry_jobs` are absent from the live production catalog, although the candidate exporter queries them.

Candidate migrations 001, 002, and 004 now contain explicit preflight guards so these missing prerequisites abort the migration transaction before a replacement function is installed. This is a safety stop, not a completed migration. A separate reviewed schema/lineage implementation and disposable PostgreSQL tests are still required.

- Candidate migration `20261212000200_privacy_export_fail_closed.sql` now makes the queue finalize customer and shop erasure as `REVIEW_REQUIRED` directly; it does not call the legacy tenant-wide redactors or assume an unverified checked-wrapper function exists.
- Candidate migration `20261212000500_lockdown_legacy_tenant_wide_redaction.sql` revokes direct service/API execution of the unsafe legacy customer/shop redactors, including the staging checked wrapper where present.
- This candidate migration and its privilege test are unexecuted.
- No customer erasure or shop-redact implementation has been deployed.


## Confirmed additional FK details

A follow-up read of the exact constraint definitions confirmed:
- `delivery_generation_incidents` has three RESTRICT references: delivery request, provider event, and intervention.
- `delivery_retry_commands` has RESTRICT references to delivery request and intervention.
- `delivery_retry_jobs` has RESTRICT references to delivery request, the composite retry-command key, and background job.
- `email_usage_reservations` references delivery requests with CASCADE.
- `email_usage_measurements` references delivery attempts with RESTRICT.
- `email_usage_reservation_events` references reservations with RESTRICT; its `delivery_request_id` is present as a column but is not an FK in the inspected schema.
- `order_attributions` cascades on order deletion but sets opportunity, intervention, and recovery references NULL.
- `revenue_ledger` sets order, opportunity, recovery, and attribution references NULL; tenant deletion cascades.

This means delivery retry/incident and email usage tables must be included in the exact deletion/anonymization transaction plan, not treated as harmless child rows.


### Live production event-provenance inspection — 2026-12-12

A second read-only catalog/data-shape inspection was performed against production. It does not authorize a backfill:

- `shopify_connections` contains 4 active connection rows across 3 tenants. No duplicate normalized shop domain was found within a tenant.
- `webhook_events` contains 132 Shopify rows in the inspected dataset: 130 have a `metadata.shop_domain` value and 2 do not. None of the 132 rows has `metadata.ingress_hmac_verified = true`. Only 3 rows have `metadata.shopify_webhook_id = source_event_id`.
- `canonical_events` contains 166 rows: 131 reference a `webhook_events` row and 35 have no webhook link. Of the linked rows, 130 resolve through metadata to a shop domain and one resolves to a webhook row with no shop domain. No linked row's webhook metadata has the HMAC attestation flag.
- The current live `webhook_events` schema has no `shopify_connection_id`; its only direct relationship from `canonical_events` is the nullable `webhook_event_id` FK.
- Production has 3 customer rows and 2 checkout rows; all 3 customers have a Shopify customer ID and both checkouts have a Shopify checkout ID. These IDs alone do not establish which installed connection owns the records.
- `shopify_pixel_event_inbox_v2` is absent from the live production catalog, so the connection-bound pixel inbox migration is not evidence of live lineage.

**Backfill decision:** do not populate connection pins from `metadata.shop_domain` alone. The existing event metadata has no durable HMAC-verification attestation, and the delivery-ID equality check is present on only a small subset. A future backfill may use a webhook row only after the exact production ingress writer/RPC is inspected and proves that the metadata domain is written after raw-body HMAC verification and that the stored delivery identity is the Shopify delivery ID. Until then, those rows remain untrusted for connection ownership. Canonical rows without webhook links, webhook rows without domains, and all roots without a verified provenance chain remain unpinned/manual-review.

The candidate lineage design must therefore:
1. Add nullable connection pins first, with composite tenant/connection foreign keys where the existing schema supports them.
2. Pin only rows whose source chain can be traced to a verified connection identity; do not infer ownership from email, Shopify entity IDs, or domain metadata lacking verified-ingress provenance.
3. Propagate pins down parent-child relationships only when all parent references resolve to exactly one connection and agree. Mixed, orphaned, or ambiguous relationships stay NULL and block privacy export/redaction with `REVIEW_REQUIRED`.
4. Keep new ingress writes connection-aware from the first durable write; legacy unpinned records must not silently inherit the current active connection.


### Ingress writer audit — additional NO-GO finding, 2026-12-12

Read-only inspection of the live database function catalog found no `receive_shopify_webhook_v1` function. The relevant live writers are `henvalt.ingest_raw_webhook(uuid,text,text,text,text,jsonb,jsonb)` and `henvalt.ingest_raw_webhook_v2(uuid,text,text,text,text,jsonb,jsonb)`.

The live `ingest_raw_webhook_v2` function accepts caller-supplied `tenant_id`, payload, and metadata; it does not itself verify an HMAC, resolve a Shopify connection, or require a durable HMAC attestation. The live `resolve_shopify_tenant(text)` function resolves a tenant from an active shop-domain match only. The live catalog has a separate `verify_shopify_webhook_hmac(text,text)` helper, but the database function definitions alone do not prove that the deployed Cloudflare Worker and n8n path call it in the required order or persist an immutable attestation.

The repository's current `cloudflare/worker.js` source validates the raw-body HMAC before forwarding to n8n, but it falls back from `X-Shopify-Webhook-Id` to `X-Shopify-Event-Id`. The repository README also says the production Worker is managed separately and must be compared with the live Worker before any deployment. Therefore the repository source is not proof of the deployed ingress behavior.

**Required correction before lineage backfill or privacy compliance activation:**
- Compare the deployed Cloudflare Worker with the reviewed source and remove the event-ID fallback; require the Shopify delivery ID.
- Audit the live HENVALT_INGEST workflow and its actual webhook-ingest RPC arguments to establish exactly how `metadata.shop_domain`, webhook ID, tenant ID, and HMAC result are produced.
- Replace caller-asserted metadata with a trusted ingress contract that binds the verified request to one exact installed connection and persists a server-authored attestation that cannot be supplied by arbitrary payload fields.
- Do not treat the existing `verify_shopify_webhook_hmac` helper or a successful Worker check as proof that the shop-domain header identifies the intended connection. The webhook body HMAC and the header-derived shop identity are separate facts; the latter must be independently pinned to the installed connection.
- Revoke or constrain any alternate ingestion RPC path that can write Shopify webhook rows without the same trusted ingress contract.

Until this is complete, legacy webhook metadata is not a safe source for store-connection backfill. The new customer export and all Shopify privacy erasure topics remain fail-closed.
