# HENVALT final-egress consent and suppression review

Date: 2026-12-07  
Review base: `safety/henvalt-footer-and-claim-hardening-2026-12-06` at `08acd009b1af8c79f182fd016c158fecc332deed`  
Status: source-confirmed authorization gap; remediation design only; no production action.

## Scope

Read-only source review of:

- `supabase/migrations/20261205170000_bind_connection_scoped_sender_snapshot.sql`
- `supabase/migrations/20261205180000_mailersend_delivery_claim_leases.sql`
- `tests/candidate-sender-snapshot.pg.sql`
- `tests/candidate-sender-snapshot-bootstrap.sql`

This document does not assert that an unauthorized message was sent. It identifies a time-of-check/time-of-use gap in the candidate source path that must be closed and tested before any live delivery is enabled.

## Source observations

1. `henvalt.assert_mailersend_delivery_envelope(...)` checks the current opportunity communication eligibility, customer email consent, recipient equality, and active email suppressions. It also checks sender/profile/connection and message-envelope consistency.
2. `henvalt.begin_mailersend_delivery_egress_v2(...)` locks the intervention, delivery request, and attempt, validates the claim/fence/lease, and calls `henvalt.mark_mailersend_provider_egress_started(...)`.
3. `henvalt.mark_mailersend_provider_egress_started(...)` rechecks intervention/request state, exact Shopify connection, provider configuration, sender identity/profile snapshot, envelope fingerprint, and the global provider-send interlock. In the inspected definition it does **not** re-run `evaluate_opportunity_communication_eligibility`, check `customers.email_consent`, or check `email_suppressions`.
4. The candidate PostgreSQL fixture invokes the envelope assertion and later invokes the egress marker, but its normal success path does not mutate consent or insert a suppression between those steps. It therefore does not test the race.

## Finding

**High priority: consent/suppression are checked during preflight but are not visibly revalidated at the final egress authorization boundary.**

If a customer opts out or a suppression is activated after the envelope assertion but before the final egress marker, the final marker's current source does not itself reject the changed communication state. The parent/request/attempt locks do not by themselves serialize changes to the customer-consent or suppression rows.

This is a source-level authorization gap, not evidence of a live send or an observed customer impact. Confirm whether any deployed wrapper or database trigger adds an additional serialization guarantee before treating this candidate source as the deployed behavior.

## Required remediation design

- Put the final communication-eligibility and suppression decision inside the same database transaction that authorizes provider egress.
- Establish a deterministic lock order for the customer/consent state and any matching suppression rows, coordinated with the opt-out and suppression writers. Do not add ad-hoc locks without reviewing those writers for deadlocks and lock-order inversion.
- Re-evaluate the exact opportunity/customer/recipient and active suppression state after acquiring those locks, immediately before the durable egress marker is committed.
- Preserve existing exact-connection, sender-envelope, claim-token, fence-epoch, lease-expiry, generation, and global default-deny checks.
- Define the egress authorization commit as the linearization point: if an opt-out/suppression transaction wins the relevant lock first, egress must fail; if the egress authorization transaction wins first, the opt-out writer must serialize behind it. Document this ordering explicitly.
- Keep the provider HTTP request outside the SQL transaction; the durable marker must remain the one-way boundary that makes ambiguous provider outcomes non-retryable without reconciliation.

## Required acceptance tests

1. Consent true and no suppression: preflight and final authorization pass.
2. Customer opts out after preflight but before final authorization: final authorization fails and no egress marker is written.
3. A matching email/customer suppression is activated after preflight: final authorization fails and no egress marker is written.
4. Concurrent opt-out versus final authorization: deterministic two-session test proves exactly one lock ordering wins; no state permits an opt-out that committed first to be followed by an authorized send.
5. Repeat for exact connection/customer identity and verify no cross-store customer or suppression lookup can authorize the wrong connection.
6. Existing claim lease, retry generation, stale profile, provider interlock, and late-result race suites continue to pass.

## Test-fixture limitation

The checked-in sender-snapshot bootstrap explicitly describes itself as a focused synthetic fixture, not a production schema clone. Its helper stubs and reduced schema cannot prove production triggers, grants, foreign keys, or lock behavior. A faithful schema clone or equivalent production DDL/trigger/privilege evidence is required before promoting the migration.

## CI correction in this branch

The candidate MailerSend workflow now asks Deno 2 to prepare the npm `node_modules` directory during both type-check steps using `--node-modules-dir=auto`. This addresses the observed Deno inability to resolve the repository's `npm:openai` dependency from `node_modules`. It is a proposed CI correction until the workflow is run and passes on this branch.

## Explicit non-actions

No SQL migration was changed. No production or staging database was accessed or modified. No n8n workflow was exported or changed. No Shopify app configuration, deployment, MailerSend request, email, charge, merge, or release was performed.
