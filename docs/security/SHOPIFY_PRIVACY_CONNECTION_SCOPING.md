# Shopify privacy erasure: connection-scoped implementation plan

Status: engineering design only. No database migration, Edge Function deployment, Shopify configuration change, or production action is authorized by this document.

## Why this is a launch blocker

The staging privacy handler accepts the three Shopify compliance topics and durably queues signed requests. The lease-backed worker deliberately returns `review_required` for both customer and shop erasure because its current database operations cannot prove connection-level ownership.

The legacy `henvalt.redact_shopify_shop_data(uuid)` implementation detaches the privacy receipt and deletes the entire tenant. It must never be called for a single-shop `shop/redact` request when a tenant may own multiple Shopify connections.

The legacy customer redaction routine also matches by tenant plus Shopify customer ID/email, not by Shopify connection. That is unsafe for a tenant with multiple stores.

## Schema facts observed in staging

The following tables already have `shopify_connection_id` columns and foreign keys to `henvalt.shopify_connections(id)`:

- `customers`, `checkouts`, `orders`, `sessions`
- `canonical_events`, `webhook_events`
- `opportunities`, `recovery_sequences`, `recovery_interventions`
- `delivery_requests`, `delivery_attempts`, `pixel_keys`

Several dependent tables do not carry a direct connection ID and must be reached through authoritative foreign-key relationships (for example conversations, messages, provider events, tracking tokens, attribution, revenue ledger, and billing measurements). Do not infer ownership from tenant ID alone.

The current staging dataset has no populated customer/event/checkout records suitable for multi-store acceptance testing. A successful SQL run against empty tables is not evidence of correct erasure.

## Required implementation design

### 1. Resolve and pin the connection

For each queued request, resolve exactly one `shopify_connections` row using all of:

- `shop_domain`
- signed `shopify_shop_id` stored in the HMAC-covered request body
- request tenant ID, where present

Require the connection to be unambiguous and active or otherwise explicitly retained for compliance processing. Persist the resolved connection UUID on the privacy request (new nullable FK column, backfilled only where mapping is unique). If resolution is ambiguous, retain the request as `REVIEW_REQUIRED`; never guess.

### 2. Customer erasure

Change the lease-checked customer worker to pass the pinned `shopify_connection_id` into a new connection-scoped erasure routine.

Every root match must include both connection ID and tenant ID:
- customer row by Shopify customer ID and/or email
- checkout, order, session, event, opportunity, and recovery records
- delivery and provider records
- consent/suppression and conversation records

For dependent rows without a direct connection ID, derive the affected IDs from connection-scoped roots and follow verified tenant-qualified foreign keys. Do not use email-only tenant-wide updates if the same email can exist in another store. If a dependent record cannot be attributed unambiguously to the connection, do not delete it broadly; record a review condition and do not mark the request complete.

Preserve financial/accounting records only where legally required, and remove or anonymize personal identifiers from those records using a documented retention policy. Do not erase merchant-wide billing configuration or another store's ledger.

### 3. Shop erasure

Replace tenant deletion with a per-connection teardown transaction. It must:
- verify the privacy request lease and pinned connection ID
- stop/disable that Shopify connection and revoke/clear its credentials through the established secret lifecycle
- delete or anonymize only records rooted in that connection
- remove that connection's pixel keys and webhook mappings
- preserve the tenant, memberships, other Shopify connections, and their data
- detach and complete the privacy receipt only after all scoped operations succeed

If the tenant has no remaining Shopify connections, tenant cleanup is a separate lifecycle policy and must not be implicit in the Shopify shop-redact handler.

### 4. Remove dangerous legacy entry points

Before enabling compliance topics, revoke direct execution of tenant-wide legacy erasure RPCs from API roles and service roles unless an audited internal caller still requires them. Prefer replacing them with explicit fail-closed wrappers. Confirm effective privileges and nested SECURITY DEFINER call paths; a privilege revocation must not be mistaken for a substitute for correct scoped logic.

### 5. Data integrity and concurrency

- Lock the privacy request row and validate its lease token/expiry in the same transaction as erasure.
- Prevent new ingestion/recovery work for the connection while erasure is running.
- Ensure retry/idempotency behavior: repeated request delivery must not expand scope or report success early.
- Keep a minimal, non-PII audit receipt sufficient to prove processing outcome.
- Fail closed on missing connection ownership, inconsistent tenant IDs, orphaned dependent records, or unexpected row counts.

## Required disposable-database acceptance tests

Create two Shopify connections (Store A and Store B) under the same tenant, with overlapping customer email addresses and deliberately distinct Shopify customer IDs. Seed representative records for both stores across every table in the ownership map.

1. Customer A redaction removes/anonymizes only Store A's customer-linked data.
2. Store B's customer, checkout, order, session, events, recovery, delivery, conversation, provider, attribution, ledger, and billing rows remain byte-for-byte unchanged.
3. Same email in Store B is not matched by Store A's request.
4. Shop A redaction removes only Store A's connection and its scoped data; Store B connection and all Store B data remain.
5. A request with missing/ambiguous shop mapping remains `REVIEW_REQUIRED` and performs zero destructive writes.
6. Expired/wrong lease token performs zero destructive writes.
7. Replayed webhook is idempotent and cannot change the target connection.
8. Any injected FK/orphan/ownership inconsistency fails closed and does not mark the request completed.
9. Verify all three Shopify topics: `customers/data_request`, `customers/redact`, `shop/redact`.
10. Assert the legacy tenant-delete routine cannot be invoked by API/service roles and is not called by the worker.

## Exit criteria

Do not register or enable Shopify compliance webhooks in production until:
- the connection ownership map is complete and reviewed;
- the new migration and worker are tested on a disposable PostgreSQL database with populated multi-store fixtures;
- the tests above pass, including zero cross-store mutation assertions;
- the production privacy Edge Function and database contract are deployed together in a controlled release;
- a post-deploy, non-destructive verification confirms the active handler and RPC versions.

This document is not evidence that the implementation or tests have passed.


## Additional staging source review (2026-12-12)

A second read-only pass against the active staging Edge Function (version 3) and live PostgreSQL definitions found important implementation details that refine the plan:

- `henvalt.customers.shopify_connection_id` already exists and has a restrictive FK to `shopify_connections(id)`. The active fail-closed customer wrapper's comment saying customer rows lack an authoritative connection FK is stale. Do not add a duplicate column.
- The same direct connection FK exists on `checkouts`, `orders`, `sessions`, `canonical_events`, `webhook_events`, `opportunities`, `recovery_sequences`, `recovery_interventions`, `delivery_requests`, and `delivery_attempts`. `pixel_keys` has a cascading connection FK.
- `shopify_privacy_requests` currently has no `shopify_connection_id` column/FK. This is the primary missing durable link between the signed receipt and the verified connection.
- The Edge Function currently queries `shopify_connections` with `select=tenant_id,shopify_shop_id`, not `id`. It verifies the signed Shopify shop ID but discards the connection UUID before calling `persist_shopify_privacy_request`.
- `persist_shopify_privacy_request` currently accepts tenant/domain/shop ID but no connection UUID; it persists no connection FK. It deduplicates by webhook ID and signed-payload hash, which must remain intact when the RPC signature is extended.
- `shopify_connections.shop_domain` is unique, and `(tenant_id, shopify_shop_id)` is unique. The handler's `limit=2` check plus signed shop ID comparison is a good start, but the connection UUID must be selected and pinned to the receipt atomically.
- The staging customer-redaction routine remains a lease-checked no-op returning `review_required`. The staging shop-redaction wrapper also remains a lease-checked no-op. The unguarded legacy shop routine still deletes the tenant.

### Revised implementation sequence

1. Add nullable `shopify_connection_id` to `shopify_privacy_requests` with an FK to `shopify_connections(id)` (initially `ON DELETE SET NULL` or `RESTRICT` must be chosen deliberately; for compliance receipts, preserving the request while explicitly detaching a removed connection may be appropriate).
2. Extend `persist_shopify_privacy_request` to accept and validate the connection UUID against tenant, domain, and signed shop ID. Preserve all current webhook-ID/hash conflict behavior.
3. Update the Edge Function to select `id,tenant_id,shopify_shop_id`, verify all three identity dimensions, and pass the UUID to the persistence RPC.
4. Extend the lease claim result with the pinned connection UUID and require the worker to validate that it still belongs to the request's tenant/domain/shop ID before any mutation.
5. Implement customer erasure using only connection-scoped root IDs. Remove email-only tenant-wide matching; if identity resolution is ambiguous, remain `REVIEW_REQUIRED`.
6. Implement shop erasure as per-connection teardown, including credentials, connection-owned records, and pixel keys. Do not call tenant deletion.
7. Build populated multi-store fixtures and execute the acceptance matrix in a disposable database.

No migration or Edge Function code has been deployed as part of this review. This section records verified source/schema observations and does not change the launch gate.


## Foreign-key ownership map from live staging (read-only review)

The live staging FK graph confirms that a safe implementation cannot be a simple `DELETE FROM ... WHERE tenant_id = ...` sweep. The following distinctions matter:

### Directly connection-owned roots

These tables have direct `shopify_connection_id` FKs:
- `customers` (connection FK is RESTRICT; tenant FK is CASCADE)
- `checkouts` (connection RESTRICT; tenant CASCADE)
- `orders` (connection RESTRICT; tenant CASCADE)
- `sessions` (connection RESTRICT; tenant CASCADE)
- `canonical_events` (connection RESTRICT; tenant CASCADE; webhook event SET NULL)
- `webhook_events` (connection RESTRICT; tenant CASCADE)
- `opportunities` (connection RESTRICT; tenant CASCADE)
- `recovery_sequences` (connection RESTRICT; tenant CASCADE)
- `recovery_interventions` (connection RESTRICT; tenant CASCADE)
- `delivery_requests` (connection RESTRICT; tenant CASCADE)
- `delivery_attempts` (connection RESTRICT; tenant CASCADE)
- `pixel_keys` (connection CASCADE; tenant CASCADE)

The RESTRICT constraints mean per-connection deletion must explicitly process dependent rows in a safe order; deleting the connection first will fail while those rows exist.

### Dependent rows reachable through scoped roots

The FK graph includes:
- `customer_conversations` → customer, delivery request, intervention, opportunity, recovery sequence
- `conversation_messages` → conversation and provider event, with several composite tenant-qualified FK constraints
- `messages` → intervention and tracking token
- `tracking_tokens` → intervention
- `session_aliases` → composite session reference + tenant
- `order_attributions` → order, opportunity, intervention, recovery sequence
- `revenue_ledger` → order, opportunity, recovery sequence, attribution
- `provider_events` → delivery request (and tenant)
- `delivery_generation_incidents` → delivery request, intervention, provider event
- `delivery_retry_commands` / `delivery_retry_jobs` → delivery request, intervention, background job
- `email_usage_reservations` → delivery request; `email_usage_measurements` → delivery attempt
- `email_usage_reservation_events` → reservation

These need to be deleted/anonymized only by deriving their IDs from the verified connection's root IDs and validating tenant equality. Some constraints are composite and unusually shaped; the full constraint definitions must be inspected before writing delete statements.

### Tenant-wide records that must not be deleted as part of one store's erasure

The FK graph shows tenant-scoped tables without a direct connection FK, including:
- `billing_accounts`, `billing_periods`, `billing_measurements`, `billing_usage_charges`
- `provider_configs`, `sending_identities`
- `tenant_memberships`, `background_jobs`
- `email_suppressions` (customer FK is SET NULL, tenant FK is CASCADE)
- `audit_log`, `processing_errors`

Do not delete these wholesale for `shop/redact`. Billing and audit records need an explicit retention/anonymization policy. Merchant-level provider configuration, sending identities, memberships, and background jobs may be shared by Store B. Suppression records may be required to prevent future unwanted sends and need a deliberate privacy/consent policy rather than blind deletion.

### Newly identified design constraints

1. The privacy request table has no connection FK today; the candidate additive migration adds it.
2. Most core operational tables have restrictive connection FKs. The teardown must delete children first, then the roots, then the connection.
3. Tenant-level records are not proof of store ownership. They must be preserved unless a verified store-specific reference exists.
4. The FK graph alone is insufficient: tables with no FK may still contain denormalized IDs, JSON payloads, hashes, provider identifiers, or personal data. The ownership inventory must include columns and indexes, not just constraints.
5. `shop/redact` and `customers/redact` need different retention rules. Store removal should not automatically delete tenant billing history; individual customer erasure may require anonymization in accounting ledgers instead of deletion.

No destructive routine has been authored or run. The next code step is a schema-specific ownership inventory and a staged delete/anonymize plan, followed by populated two-store tests.


## Additional critical finding: customer data export is also tenant-scoped

The live staging `export_shopify_customer_data_with_lease` validates the privacy request lease, then calls `export_shopify_customer_data(tenant_id, customer_id, email)`. The underlying export routine matches customers and dependent data by tenant and/or email, without a `shopify_connection_id` predicate.

This is not only a deletion-isolation issue. A `customers/data_request` received for Store A can currently include matching customer, checkout, order, event, delivery, conversation, suppression, and other records from Store B when both stores belong to one tenant or share the same customer email.

Therefore the privacy launch gate covers all three topics:
- `customers/data_request`: export must be pinned to the verified connection and must not disclose another store's data.
- `customers/redact`: deletion/anonymization must be pinned to the verified connection.
- `shop/redact`: store teardown must remove only that connection's data.

The export function's JSON response currently includes broad tenant-scoped operational records and some tenant-wide records such as email suppressions, processing errors, background jobs, and audit entries. Each must be classified as connection-owned, customer-owned, tenant-wide, or legally retained. The export must include only records that can be authoritatively attributed to the requesting connection/customer; ambiguous rows should not be silently included.

This finding raises the severity of the issue: do not enable production compliance webhooks until export isolation is tested as rigorously as deletion isolation.


## Further finding: the customer export worker currently materializes tenant-wide data

Read-only inspection of the live staging SQL definitions confirmed:
- `export_shopify_customer_data_with_lease` validates the request lease, then invokes `export_shopify_customer_data(tenant_id, customer_id, email)`.
- The underlying routine queries customers, checkouts, orders, sessions, opportunities, conversations, delivery requests/attempts, messages, provider events, interventions, tracking tokens, webhook events, processing errors, background jobs, audit entries, suppressions, and canonical events using tenant-wide and/or email predicates.
- It does not consistently filter those records by `shopify_connection_id`.
- The wrapper stores the resulting JSON in `shopify_privacy_requests.result_payload` for up to 30 days.

This is a potential cross-store disclosure in the export pipeline. The worker currently finishes the request as `REVIEW_REQUIRED`, but that does not make materializing the overly broad export safe.

### Candidate mitigation added (not deployed)

Two new candidate files have been added:
- `supabase/migrations/candidate/20261212000200_privacy_export_fail_closed.sql`
  - Replaces the lease-checked export wrapper so it clears any prior result payload and does not call the tenant-wide export routine.
  - Returns an explicit `connection_scoped_customer_export_not_implemented` review disposition.
  - Updates the queue processor to preserve that reason instead of incorrectly labeling the customer as not found.
- `supabase/tests/privacy_export_fail_closed.test.sql`
  - Disposable-database regression test: synthetic request → lease → export wrapper → assert no result payload → assert durable `REVIEW_REQUIRED`.

This is an interim safety stop, not a functioning customer export. It intentionally withholds the export until connection-scoped collection and two-store tests are implemented. The old low-level tenant export routine still exists and must be reviewed for effective privileges and other callers; this candidate wrapper change alone does not prove all alternate entry points are closed.

No candidate migration or test has been executed. No staging or production changes have been made.


The same live ACL review found that the low-level `export_shopify_customer_data(uuid,text,text)` routine is `SECURITY DEFINER` and grants `EXECUTE` to `service_role`. That is an additional direct API/PostgREST entry point to the tenant-wide exporter, separate from the lease worker. The candidate fail-closed migration now revokes direct execution from `public`, `anon`, `authenticated`, and `service_role`; the disposable regression test asserts that `service_role` no longer has execute privilege. This must still be validated in a disposable database, and any legitimate internal callers must be migrated to a scoped implementation before the change is deployed.


## Operational exposure check (read-only)

- Staging has an active cron job invoking `henvalt.process_shopify_privacy_queue(5,120)` every minute. At the time of inspection, staging had zero privacy request rows and zero stored export payloads. This is a point-in-time observation, not a guarantee about future queue contents.
- Production also exposes a `SECURITY DEFINER` `henvalt.export_shopify_customer_data(uuid,text,text)` routine with `EXECUTE` granted to `service_role`. The production privacy worker wrapper was not present in the returned function inventory for this check, so do not infer that the staging cron path is deployed in production.
- The candidate privilege revocation therefore needs a production-specific migration/review as well; do not assume the staging candidate migration alone addresses the production API surface.


A follow-up read of the production function definition confirms it contains the same tenant/email-based export predicates as staging, including the same broad JSON collections. Production's low-level function is `SECURITY DEFINER` and has `EXECUTE` granted to `service_role`. This confirms the unsafe direct export capability exists in production; it does not prove that any cross-store export has actually been requested or disclosed.


A separate candidate migration, `supabase/migrations/candidate/20261212000300_privacy_export_api_entrypoint_lockdown.sql`, isolates the direct `service_role` privilege revocation for environments where the staging queue-worker replacement in migration 002 is not present (notably the currently inspected production schema). It is additive and idempotent, but remains unexecuted and requires caller/dependency review before any production application.


## Export query-to-ownership matrix (reviewed against the current function body)

The legacy export response has the following sections. This matrix is the required scope rule for the replacement; it is not permission to reuse the old tenant-wide query.

| Export section | Current selection pattern | Required connection-scoped rule |
|---|---|---|
| `customer` | Tenant + Shopify customer ID OR email | Match only customers where `shopify_connection_id = request connection`; email is secondary identity only within that connection. |
| `checkouts` | Tenant + customer UUID OR email | Require the checkout's own connection ID; derive customer UUIDs only from that same connection. |
| `orders` | Tenant + customer UUID OR checkout email | Require order connection ID and any joined checkout to share the same connection and tenant. |
| `sessions` | Tenant + customer UUID OR checkout session reference | Require session connection ID; session-reference joins must remain inside the same connection. |
| `opportunities` | Tenant + customer UUID OR checkout UUID | Require opportunity connection ID and scoped customer/checkout roots. |
| `conversations` | Tenant + customer UUID | Derive only from scoped customer IDs and verify tenant-qualified customer FK. |
| `conversation_messages` | Join through conversation/customer | Derive only from scoped conversation IDs; verify provider-event references do not cross tenant/connection scope. |
| `delivery_requests` | Tenant + recipient email OR conversation reference | Require delivery request connection ID; never include by email alone. |
| `delivery_attempts` | Join to delivery request plus tenant/email | Require both attempt and parent delivery request to match the pinned connection. |
| `messages` | Tenant + recipient email | Derive through scoped intervention IDs; recipient email alone is insufficient. |
| `provider_events` | Tenant + recipient email | Derive through scoped delivery request IDs; recipient email alone is insufficient. |
| `recovery_interventions` | Tenant + recipient email OR opportunity/customer | Require intervention connection ID and scoped opportunity/customer roots; no email-only branch. |
| `tracking_tokens` | Join through intervention + tenant/email | Derive only from scoped intervention IDs. |
| `unsubscribe_tokens` | Tenant + customer UUID | Derive only from scoped customer IDs; retain token state only if policy requires it. |
| `webhook_events` | Tenant + customer IDs/email in JSON | Require webhook event connection ID; parse only customer identifiers attributable to the pinned connection. |
| `processing_errors` | Tenant + entity UUID or JSON IDs/email | Include only when entity UUID resolves to a scoped root; JSON/email-only records remain excluded or manual-review. |
| `background_jobs` | Tenant + JSON IDs/email | Do not export tenant-wide jobs. Include only when a durable connection/root FK proves ownership; otherwise exclude/review. |
| `audit_log` | Tenant + entity UUID or JSON IDs/email | Include only records tied to scoped root IDs and an explicit export policy; do not use email-only payload matching. |
| `email_suppressions` | Tenant + customer UUID OR email | Include customer-linked suppressions only when customer UUID belongs to this connection; email-only tenant suppressions are ambiguous/shared and require policy review. |
| `events` (`canonical_events`) | Tenant + customer reference OR email | Require canonical event connection ID and match customer ID within that connection. |

### Export design implications

1. Resolve one or more customer UUIDs from the pinned connection first. Never start with tenant-wide email matching.
2. Build explicit arrays/CTEs for scoped checkout, order, session, opportunity, intervention, conversation, delivery, and event IDs. Every dependent JSON collection must derive from those arrays.
3. For each dependent record, verify the complete tenant-qualified FK chain. Do not infer store ownership from a matching email or a free-form JSON payload.
4. Treat ambiguous tenant-level operational records as excluded/manual-review rather than broadening the export.
5. Keep the export response minimal and documented. Avoid blindly serializing `to_jsonb(row)`; it may expose internal fields, credentials, tokens, or unrelated metadata.
6. Test two stores under one tenant with the same email and distinct Shopify customer IDs. Assert the Store A export contains no Store B IDs, tokens, content, event payloads, order data, or internal job/audit records.

This matrix is the implementation checklist for the connection-scoped replacement function.


## Candidate connection-scoped customer export implementation added

A further candidate migration now exists:
`supabase/migrations/candidate/20261212000400_connection_scoped_customer_export.sql`.

It replaces the interim export hold only after the connection-pin migration and fail-closed worker migration. Its current design:
- Requires tenant ID, pinned Shopify connection UUID, and Shopify customer ID.
- Verifies the pinned connection belongs to the tenant.
- Resolves customers, checkouts, orders, sessions, opportunities, recovery sequences, interventions, delivery requests, conversations, provider events, and dependent messages/tokens from IDs scoped to that connection.
- Restricts webhook and canonical events to the pinned connection.
- Restricts email suppression export to rows linked by scoped customer UUID; email-only tenant suppression records are ambiguous.
- Withholds the entire export for manual review when matching tenant-only processing errors, background jobs, audit rows, or email-only suppression records cannot be attributed to a store.
- Withholds the export if a conversation's tenant-qualified relationship chain or a conversation message's provider-event link does not resolve entirely inside the pinned connection.
- Uses explicit field exclusions for credential-like tokens, provider payloads, and internal metadata instead of blindly exporting every column.
- The lease wrapper refuses email-only requests without a Shopify customer ID, persists only a scoped result, and keeps the 30-day result expiry.

A new disposable regression test,
`supabase/tests/privacy_export_two_store_isolation.test.sql`, creates two stores under one tenant with the same customer email but different Shopify customer IDs, checkouts, and orders. It asserts the Store A export contains Store A's records and none of Store B's records.

### Important status and known limitations

- The new export migration and two-store test are committed but NOT executed.
- The two-store test currently covers customer, checkout, and order roots. It does not yet populate every dependent table (sessions, recovery, conversations, delivery, provider events, tokens, events, and webhooks).
- The replacement intentionally omits ambiguous tenant-only operational records rather than guessing store ownership. If those records might be relevant, the request is held for manual review.
- Payload/metadata/header/attachment fields are excluded from some sections pending a deliberate PII and secret-field policy; export completeness must be reviewed against Shopify's current privacy requirements before release.
- Customer erasure and per-connection shop erasure remain unimplemented.
- No SQL tests or candidate migrations have been executed. No staging or production changes have been made.


## Follow-up implementation refinement and CI result (2026-12-12)

The candidate connection-scoped export was tightened after reviewing the live FK definitions:
- Recovery interventions are now selected only when both their opportunity and recovery sequence resolve to the pinned connection.
- Delivery requests are selected only through scoped interventions, with any optional opportunity reference also required to be scoped.
- Conversation records are included only when customer, opportunity, intervention, delivery request, and recovery sequence references all resolve to the same scoped ID sets.
- A candidate conversation with a mixed-store relationship, or a conversation message whose provider event does not resolve through a scoped delivery request, forces manual review.
- The export wrapper now locks and revalidates the pinned connection's tenant, domain, and signed Shopify shop ID before producing the result.
- Functions use an empty search path and schema-qualified application objects. Internal scoped export helper execution is revoked from API/service roles.

The GitHub Actions run associated with the current PR head completed successfully, but its only successful job was `static-validation` (Shopify TOML and extension-source checks). The Shopify app deployment job was skipped. **This workflow does not execute PostgreSQL migrations or SQL regression tests**, so it is not evidence that the candidate SQL compiles or passes.


The expanded dependent-chain test now seeds both stores with the same email and independent sessions, opportunities, recovery sequences, interventions, delivery requests/attempts, provider events, conversations/messages, recovery messages, tracking tokens, unsubscribe tokens, Shopify webhook events, canonical events, and a customer-linked suppression. It asserts Store A's export includes A's rows and excludes B's rows. It also injects mixed-store sequence, delivery-opportunity, and conversation-delivery references and asserts each causes a manual-review disposition. This is test source only; it has not been executed.


### Identity matching tightened

The candidate export now resolves the customer row by the exact Shopify customer ID within the pinned connection. Email is used only as an ambiguity signal, never as a positive selector for another customer row or event. Matching email-only checkouts, webhook events, canonical events, or tenant-only records that cannot be tied to the exact Shopify customer ID cause manual review. This avoids exporting a second customer record from the same store merely because it shares an email address.


## Customer erasure entry-point review (read-only, 2026-12-12)

The live FK and function review found additional hazards:
- Staging `redact_shopify_customer_data_checked(uuid,text,text)` is a `SECURITY DEFINER` function with `service_role` execution and calls the legacy tenant-wide `redact_shopify_customer_data` routine. Revoking the low-level routine alone would not stop service_role from invoking this wrapper, because the wrapper runs as its owner.
- Production does not currently contain that checked wrapper, but both staging and production grant `service_role` execution on the low-level tenant-wide customer redactor and the tenant-deleting shop redactor.
- Candidate migration `20261212000500_lockdown_legacy_tenant_wide_redaction.sql` now revokes direct API/service-role execution on both legacy redactors and conditionally revokes the staging checked wrapper when present. A privilege regression test covers these grants.
- The lease-backed customer and shop wrappers currently return manual-review dispositions; they do not invoke the destructive legacy functions.

### FK implications for a future customer erasure transaction

The live FK graph confirms:
- Deleting a customer cascades to `customer_conversations` and `unsubscribe_tokens`; it sets customer references to NULL in checkouts, opportunities, orders, sessions, and email suppressions.
- Deleting delivery requests cascades to delivery attempts and conversations, but is restricted by delivery-generation incidents, retry commands, and retry jobs. Email usage reservations also reference delivery requests.
- Deleting delivery attempts is restricted by email usage measurements.
- Deleting interventions is restricted by delivery-generation incidents and retry commands; messages, tracking tokens, conversations, and delivery requests have cascading references.
- Deleting opportunities cascades to recovery sequences/interventions/conversations, while attribution and revenue-ledger references may be set NULL.
- These records include operational/accounting evidence. A future erasure routine must explicitly classify each dependent record for deletion vs anonymization/retention and must not let FK cascade behavior silently decide privacy policy.

No erasure function was changed or executed in this pass. The candidate lockdown is unexecuted.



## Follow-up dependency and export-completeness review (candidate only, 2026-12-12)

A second pass against the live staging column definitions and foreign keys found that connection-owned tables still permit nullable `shopify_connection_id` values. Filtering only for the requested connection could therefore silently omit legacy/unpinned records that reference a scoped customer or dependent row.

The candidate exporter was tightened to withhold the entire export for manual review when:
- A legacy customer row with no connection pin has the same Shopify customer ID.
- A checkout, order, session, opportunity, recovery sequence, intervention, delivery request, or delivery attempt outside the pinned connection points to one of the scoped IDs.
- A Store A order/opportunity/session contains a cross-store checkout, session, or canonical-event relationship.
- A delivery request's optional recovery-sequence reference does not resolve to the same scoped recovery IDs.
- A tenant-only processing error or audit record points to any scoped root ID; known background-job payload ID paths point to scoped records.
- A delivery-generation incident, retry command, or retry job references a scoped delivery/intervention. Those records can contain personal data or cause future processing, and are not yet part of the export payload.

The candidate export now includes `session_aliases` reached through the scoped session references. It does not export incident/retry details; it withholds the export for manual review if those related records exist until their data and retention policy is explicitly handled.

New synthetic two-store test fixtures cover cross-store order checkout/session links, opportunity checkout/source-event links, session/customer links, unpinned orders/interventions, delivery recovery links, session aliases, and a delivery-generation incident. These are test source only; none have been executed.

**Important:** this improves fail-closed coverage but does not establish complete Shopify privacy compliance. The migration and all SQL tests still require execution in a disposable PostgreSQL environment, followed by a field-by-field export completeness review. No live database was changed.


## Follow-up static-review finding — email suppression ownership

A tenant-wide email suppression can be attached to a customer in another Shopify connection while sharing the requested customer's email. The exporter must withhold the result for manual review when a matching suppression is unlinked or points outside the pinned customer's ID set. A two-store regression fixture covers this ambiguity. This is a candidate-only change and remains unexecuted.



## Cross-PR note — MailerSend usage reservations (candidate PR #55, 2026-12-12)

A separate MailerSend final-egress candidate introduces
`henvalt.mailersend_email_usage_reservations`. It is tenant-owned operational
billing evidence with `tenant_id`, `delivery_request_id`, `reserved_at`,
`state`, and `updated_at`; it stores no recipient email, message body, or
provider credential. The tenant FK cascades on tenant deletion, but the
delivery-request reference is intentionally not cascaded or nulled because
the reservation participates in monthly usage accounting.

This table is **not** currently part of the scoped customer export payload or
the customer-erasure routine. Before the MailerSend candidate is promoted,
the privacy/retention policy must explicitly decide whether to retain the
request reference as pseudonymous billing evidence, or to detach/delete it
while preserving the tenant-level usage count. Do not silently cascade this
row during customer erasure: doing so could undercount email usage and permit
additional sends. It must be added to the customer-erasure dependency and
billing-retention review.
