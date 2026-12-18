# Shopify webhook idempotency and replay policy (candidate)

Status: design and acceptance contract only. This document does not authorize a migration, deployment, or live Shopify subscription change.

## Decision

Do not use a permanent unique constraint on (connection_id, topic, SHA-256(raw_body)) as the primary event deduplicator.

Shopify documents:
- X-Shopify-Webhook-Id as the unique identifier for an individual delivery and recommends it for retry deduplication.
- X-Shopify-Event-Id as a correlation ID shared by deliveries produced by the same merchant action; multiple subscriptions can receive separate deliveries with different webhook IDs but the same event ID.
- Full resource payloads as the default. Reduced include_fields payloads can be identical across multiple qualifying changes; Shopify documents debouncing for identical reduced payloads, but that does not establish that an application may permanently discard every byte-identical full payload.

References:
- https://shopify.dev/docs/apps/build/webhooks/verify-deliveries
- https://shopify.dev/docs/apps/build/webhooks/delivery-structure
- https://shopify.dev/docs/agents/orders/order-webhooks

## Identity layers (do not conflate them)

1. Authentication: verify Shopify HMAC over the exact raw request body before parsing or using the payload. The body HMAC does not authenticate delivery headers.
2. Connection and topic authorization: resolve the opaque ingress capability to exactly one active Shopify connection and exact allowlisted topic. Validate the shop domain against that connection. This remains the security boundary for ingress routing.
3. Delivery retry idempotency: use (connection_id, topic, X-Shopify-Webhook-Id) as the delivery key. A repeated ID with the same body digest is a retry and returns the prior durable receipt. A repeated ID with a different digest is a conflict and must not overwrite the first receipt.
4. Merchant-action correlation: retain X-Shopify-Event-Id as an untrusted correlation hint, not as the sole unique key and not as an authentication factor.
5. Business-effect idempotency: independently enforce idempotency in domain writes and side effects. A webhook delivery is not proof that a new business transition occurred.

## Raw-body digest policy

Compute SHA-256 over the exact HMAC-verified raw bytes and retain the digest for audit/anomaly detection. Do not place a permanent unique constraint on (connection_id, topic, digest) and do not silently return duplicate solely because that digest already exists.

If a different delivery ID arrives with the same connection, topic, and digest:
- retain a distinct delivery receipt keyed by its delivery ID;
- link the matching digest as a possible duplicate/replay observation;
- do not silently discard it at ingress;
- let the topic-specific domain processor apply the idempotency/version rules below;
- emit a bounded, redacted security/diagnostic signal (never log the capability URL or raw payload).

This preserves the ability to observe and reconcile deliveries without assuming that identical bytes always mean identical business intent. A digest match is a signal, not proof of replay.

## Topic policy matrix

The resource key and freshness/version predicate must be implemented per payload contract and verified against actual Shopify payload fixtures. Never assume every topic has updated_at, a monotonic sequence, or the same resource shape.

| Topic family | Ingress behavior | Domain-side idempotency / freshness |
|---|---|---|
| orders/create, orders/updated, orders/paid, orders/cancelled | Persist each unique delivery ID; correlate Event ID; preserve digest observations | Key by exact connection + Shopify order ID. Reconcile current order state; apply monotonic resource version/timestamp only where payload contract supports it. Ledger/recovery side effects need their own unique business keys and confirmed-state guards. |
| refunds/create | Persist each unique delivery ID | Key financial effect by connection + refund ID (and relevant transaction identity); enforce unique ledger posting and reconcile refund state. |
| order_transactions/create | Persist each unique delivery ID | Key by connection + transaction ID; enforce unique financial posting and validate parent order relationship. |
| checkouts/create, checkouts/update | Persist each unique delivery ID | Key by connection + checkout ID. Use a validated version/timestamp when present; otherwise fetch/reconcile current state. Never use body digest as permanent uniqueness. |
| carts/create, carts/update | Persist each unique delivery ID | Key by connection + cart identity. Apply freshness only if a trustworthy version exists; otherwise treat delivery as a reconciliation trigger, not an ordered state transition. |
| customers_email_marketing_consent/update | Persist each unique delivery ID | Key by connection + customer identity; apply the latest verified consent state with explicit revocation precedence. Do not infer ordering from arrival time alone. |
| app/uninstalled | Persist each unique delivery ID and enter a connection lifecycle transition | Fence the exact connection generation. Repeated uninstall for the same generation is idempotent; a later reinstall must create/activate a new generation and must not be disabled by a stale uninstall delivery. |

## Unsigned-header replay threat

Because Shopify's HMAC authenticates the body but not the delivery ID, an actor who has both a valid capability and a previously valid body may be able to submit that body with a changed delivery ID. Delivery-ID deduplication alone does not prove that this is impossible.

Do not pretend a body hash solves this safely. Instead:
- capability secrecy and exact connection/topic binding remain ingress controls;
- body HMAC authenticates the payload bytes;
- digest matches with new delivery IDs are recorded as observations;
- downstream state changes and externally visible effects must be idempotent and version-fenced;
- sensitive transitions (billing, consent revocation, uninstall, recovered-order attribution) require explicit domain-level guards and reconciliation;
- add rate/volume anomaly detection without rejecting legitimate same-state updates by default.

If a future topic has a documented, stable, unique event identifier inside the HMAC-covered body, it may be used as an additional topic-specific idempotency key after fixtures prove its semantics. Do not invent one or substitute the unsigned Event ID header.

## Acceptance tests required before implementation approval

1. Same delivery ID + same body + same connection/topic: one durable delivery receipt; retry returns the same receipt.
2. Same delivery ID + different body: 409 conflict; original receipt remains unchanged.
3. Different delivery IDs + identical body + same connection/topic: two delivery receipts, one digest observation group; ingress does not silently suppress the second.
4. Same body + different connection or topic: separate scope; no cross-tenant suppression.
5. Same Event ID + different delivery IDs: correlate only; do not globally collapse receipts.
6. Concurrent same-delivery-ID requests: one receipt and deterministic retry response.
7. Concurrent different-delivery-ID, same-body requests: both receipts survive.
8. Orders/refunds/transactions: repeated domain processing cannot double-post billing or recovery ledger effects.
9. Out-of-order mutable-resource deliveries: older resource state cannot overwrite newer reconciled state.
10. Uninstall/reinstall: stale uninstall from generation N cannot disable generation N+1.
11. Consent revoke/regrant: stale event cannot restore consent over a newer revocation.
12. Crash after receipt persistence but before queue acknowledgement: retry resumes/reconciles the existing receipt without duplicate side effects.
13. Capability rotation: old/new capability overlap changes authorization only, never delivery/business identity.
14. Verify no raw body, secret, or capability URL is persisted in logs or diagnostics.

## Explicit non-goals

- No claim that Shopify delivery headers are covered by body HMAC.
- No global dedupe on Event ID.
- No permanent dedupe on body digest.
- No assumption that arrival order is event order.
- No production/staging database change, function deployment, Worker deployment, OAuth run, subscription mutation, or merchant email/send.
- No launch approval from synthetic fixtures alone.

## Gate

Implementation remains blocked until each topic has a versioned payload fixture and its resource key, freshness rule, and business-effect unique key are demonstrated against the real HENVALT schema. The production schema clone/lineage gap remains a separate release blocker.
