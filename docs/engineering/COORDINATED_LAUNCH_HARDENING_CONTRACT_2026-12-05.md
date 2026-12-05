# HENVALT coordinated launch-hardening implementation contract

Status: engineering candidate specification only. This branch is not approved for merge, deployment, production migration, provider egress, merchant messaging, or release.

## Objective

Deliver one coherent, connection-isolated recovery pipeline across Shopify webhook receipt, recovery eligibility, sender selection, delivery authorization, provider egress, attribution, and billing. Existing draft PRs #40, #42, #45, and #52 are evidence/input, not merge-ready dependencies. Do not assume their cumulative branch state is production-compatible.

## Non-negotiable invariants

1. Tenant and Shopify connection are both mandatory authorization dimensions. Every event, customer, checkout, order, opportunity, intervention, sequence, message, delivery request, sender identity, provider configuration, attempt, and ledger effect must be tied to the same tenant and exact connection where applicable.
2. No caller-supplied recipient, sender, subject, body, provider, connection, consent, or attribution value is authoritative. The server resolves these from locked database records.
3. No provider credential is released until the exact delivery has passed authoritative authorization and has a durable claim.
4. No provider network request occurs without a final atomic egress permit bound to the same attempt, immutable envelope hash, connection, tenant, and live safety gates.
5. Closing the egress gate prevents new permits. It cannot guarantee cancellation of a network request already permitted and in flight; document and test this boundary.
6. Ambiguous provider outcomes are UNKNOWN and reconciled using provider evidence. Never blind-retry an attempt that may have been accepted.
7. Distinct Shopify delivery IDs are distinct receipts, even when payload bytes are identical. A delivery ID reused with conflicting content is a conflict.
8. A Shopify Event ID correlates related deliveries; it is not a delivery deduplication key. Raw payload hashes are integrity/diagnostic evidence, not permanent event identity.
9. No production changes, production credentials, live provider calls, merchant emails, charges, or public release are part of this candidate.

## Workstream A — one authoritative delivery state machine

### A1. Choose one authorization owner
The Edge Function owns authorization, immutable envelope creation, claim, credential release, final egress permit, provider request, and outcome persistence. n8n may enqueue/dispatch only tenant ID and delivery-request ID; it must not pre-authorize or pass message fields. If the actual live n8n runtime proves it must own authorization, remove duplicate Edge authorization and document that single-owner contract. Do not support both paths.

### A2. Atomic authorization/claim RPC
Implement one SECURITY DEFINER RPC with fixed search_path and least-privilege EXECUTE grants. In one transaction:
- lock delivery request, intervention, sequence, opportunity, customer, checkout/event lineage, exact Shopify connection, sender identity, provider configuration, and consent/suppression state in a documented global lock order;
- verify tenant ACTIVE, exact connection active, all parent IDs and connection IDs agree, request due and unclaimed, intervention/sequence/opportunity eligible, recovery flow enabled, current consent and suppression, no conversion/cart advancement, and no cancellation/uninstall generation mismatch;
- resolve recipient and full message envelope from authoritative records;
- resolve sender profile and provider config from the same exact connection;
- persist immutable envelope JSON/hash and unique attempt ID;
- transition to a durable AUTHORIZED/CLAIMED state with lease and fencing token;
- return only attempt ID, envelope hash, and non-secret delivery metadata.

Do not set UNKNOWN merely because authorization was attempted. Define explicit states and legal transitions: PENDING -> AUTHORIZED -> EGRESS_PERMITTED -> ACCEPTED/REJECTED/UNKNOWN. Pre-egress failures remain safely retryable or transition to a distinct terminal policy-denied state. Lease expiry must not permit a second provider send while the first outcome is ambiguous.

### A3. Credential and egress
Retrieve provider credential only after successful atomic claim. Before HTTP egress, invoke a final atomic permit RPC that rechecks global/tenant/connection gates, attempt lease/fencing token, envelope hash, suppression/uninstall/cancel state, and attempt state. The permit is one-use and bound to that attempt. Persist provider response evidence and attempt result. Network timeout after permit => UNKNOWN and reconciliation, never blind retry.

### A4. Required tests
- two concurrent workers for one request produce one attempt and one envelope;
- stale lease/fencing token cannot send;
- disabled tenant, inactive connection, uninstall, consent revocation, suppression, flow disabled, conversion, stale generation all block before credential release;
- missing credential leaves a recoverable pre-egress state and no provider request;
- final permit denied => no provider request;
- gate closure before permit denies; closure after permit is documented as in-flight boundary;
- provider 2xx, definitive 4xx, timeout, connection reset, malformed response and duplicate callback;
- duplicate n8n/Edge authorization is impossible by contract;
- caller-supplied message fields are ignored/rejected;
- envelope hash mismatch prevents egress.

## Workstream B — exact-connection sender/provider isolation

1. Add shopify_connection_id to sending identity and provider configuration records where these are Shopify-store-specific. Add composite uniqueness/foreign-key constraints enforcing tenant/connection parent consistency. If a provider account is deliberately tenant-shared, model that as an explicit shared credential binding with authorization, never implicit tenant-wide latest-row selection.
2. Replace tenant-wide latest-row selection with exact connection-scoped selection. Reject NULL connection lineage.
3. Sender display name, from address, reply-to, footer, postal/legal profile and compliance confirmation all resolve from the exact active connection.
4. Authorization RPC calls render_shopify_sender_identity_footer(connection_id, html) directly. Remove the legacy tenant-wide renderer only after all callers are migrated and tested.
5. Renderer must remove prior marked footer blocks and regenerate from current exact profile after checking active connection and complete/confirmed profile. Marker presence must never short-circuit validation.
6. Trigger must handle INSERT and UPDATE OF body. Update control-plane RPC must refresh only pending, unclaimed messages for the same connection.
7. Add negative tests for forged/stale marker, Store A/B sender and provider isolation, inactive connection, NULL lineage, mismatched tenant/connection, missing address, update trigger, pending refresh and reactivation.

## Workstream C — Shopify webhook receipt identity and topic semantics

1. Durable delivery unique key: connection ID + topic + X-Shopify-Webhook-Id. Validate delivery ID presence and trusted ingress capability before accepting.
2. Same key + same payload digest returns original receipt/job idempotently. Same key + different digest is a conflict and must not mutate original receipt.
3. Different delivery IDs with same Event ID or identical payload digest create separate delivery receipts. Event ID is a correlation field.
4. Remove permanent uniqueness/dedup based on payload digest. Keep digest for integrity and diagnostics only.
5. Domain-effect idempotency is topic-specific: order resource/version, refund identity, transaction identity, checkout/cart identity and freshness, consent version/ordering, uninstall connection generation. Each handler needs durable unique business keys and monotonic freshness semantics.
6. Resolve connection exclusively from authenticated ingress capability/connection binding; never infer tenant or connection from unsigned shop-domain headers.
7. Capability rotation changes ingress authorization, not receipt identity. Redact capability path/header from logs.
8. Required fixtures: two deliveries same Event ID; two deliveries identical body; same delivery replay; same delivery changed body; topic mismatch; sibling connection; concurrent duplicate; crash after receipt before processing; stale order update; partial/repeated refund; failed payment; consent unsubscribe followed by delayed subscribe; delayed uninstall after reinstall.

## Workstream D — recovery graph concurrency

1. Inventory every writer of customer, checkout, order, opportunity, intervention, sequence, message, delivery request, suppression, consent, attribution and billing ledger state. Include RPCs, triggers, Edge Functions, n8n nodes and direct SQL.
2. Define and publish one global lock order. Apply it consistently to every writer; no hidden alternate writer may bypass it.
3. Use connection-scoped advisory/row locks and generation/version fencing where necessary. Ensure lock acquisition occurs before reads that drive decisions.
4. Add concurrent tests for checkout update vs recovery creation, order paid vs delivery authorization, consent revoke vs egress permit, uninstall vs reinstall, duplicate refund vs billing adjustment, and two workers claiming one delivery.
5. Verify function owners, fixed search_path, SECURITY DEFINER boundaries, EXECUTE grants, RLS interactions, constraints, triggers and indexes against actual deployed DDL.

## Validation and release gates

- Build a faithful PostgreSQL 17 schema fixture from actual production migration history/catalog. Synthetic hand-written subsets are not release evidence.
- Apply the entire migration chain from an empty database and upgrade from the actual baseline. Test rollback/recovery where supported.
- Run static, unit, PostgreSQL integration, concurrency/race, and adversarial tests.
- Export live HENVALT_INGEST, HENVALT_RECOVERY and HENVALT_DELIVERY workflows read-only; compare workflow IDs, active state, versions, node parameters, credential references and authorization ownership with checked-in fixtures. Historical sanitized exports are not runtime evidence.
- Verify staging uses synthetic events and hard-blocked provider egress. Prove no MailerSend request can occur during acceptance tests.
- Independent read-only security review must examine final diff and test output.
- No merge, production migration, deploy, Shopify production subscription mutation, merchant email, charge, or release without explicit founder approval.

## Existing candidate defects this contract must close

- PR #42 selects sender identity/provider config tenant-wide and reads tenant-wide sender name.
- PR #42 authorization marks the request UNKNOWN before credential retrieval/final egress, risking stranded pre-egress requests.
- PR #45 footer renderer returns early on a caller-supplied marker before profile validation.
- PR #45 fixture does not establish the complete INSERT/UPDATE trigger lifecycle.
- PR #52 body-hash fingerprint behavior can collapse distinct Shopify deliveries with identical payload bytes.
- PR #40 static source-order tests do not prove transactional/race semantics; historical n8n may already authorize before calling Edge.
- Existing fixtures are synthetic or sanitized historical snapshots, not faithful production-schema/runtime evidence.

## Definition of done

A candidate is eligible for independent review only when workstreams A-D are implemented coherently, the complete migration chain applies cleanly to the faithful schema fixture, acceptance tests pass, live workflow ownership is established, and staging egress is demonstrably blocked. Passing CI alone is insufficient.

A candidate is eligible for production release only after independent security review, explicit founder approval, and a separately reviewed deployment/migration runbook. This document itself authorizes none of those actions.
