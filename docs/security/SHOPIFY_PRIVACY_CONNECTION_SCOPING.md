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
