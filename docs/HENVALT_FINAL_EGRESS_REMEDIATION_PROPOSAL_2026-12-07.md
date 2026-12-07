# HENVALT final-egress remediation proposal

Date: 2026-12-07
Branch: `fix/launch-gate-ci-egress-review-2026-12-07`
Status: design proposal only; not an implementation or production authorization.

## Why this is a separate gate

The candidate MailerSend path performs communication eligibility and suppression checks in preflight (`assert_mailersend_delivery_envelope`). The claim path also invokes `get_mailersend_token_for_delivery_legacy_v1`, which is an earlier credential/preflight step. The final egress path enters `begin_mailersend_delivery_egress_v2`, which locks the intervention, request, and attempt, then calls `mark_mailersend_provider_egress_started`.

The final marker does **not** call `assert_mailersend_delivery_envelope` or `evaluate_opportunity_communication_eligibility`. It calls `build_mailersend_delivery_envelope`, whose inspected query joins the message, opportunity, customer-independent sender lineage, and connection, but does not join the customer or inspect `email_consent` / `email_suppressions`. It also does not compare the live customer email to the stored recipient. The comment inside `begin_mailersend_delivery_egress_v2` claiming that the marker rechecks consent/suppression is therefore not borne out by the called function bodies.

A customer opt-out, suppression update, or customer-email change between preflight and the final marker is therefore not ruled out by the current final-marker source. This is a candidate source-level gap, not evidence of an unauthorized production email.

## Additional concurrency issue to resolve before coding

The current lifecycle has more than one lock order:

- Final egress locks the recovery intervention, then delivery request, then delivery attempt.
- The consent cascade updates delivery requests before recovery interventions.
- The Shopify consent webhook RPC (`apply_shopify_email_consent_update`) locks a matched customer row, calls `upsert_customer`, then updates opportunities, delivery requests, interventions, and sequences.
- The HENVALT unsubscribe path locks the unsubscribe-token row, updates the customer consent row, then invokes the consent cascade.
- MailerSend suppression processing inserts/activates an email-suppression row, may then update customer consent, and invokes the consent cascade.
- The shared consent cascade updates opportunities, then delivery requests, then recovery interventions.
- This is also a concrete lifecycle lock-order inversion: consent revocation updates delivery requests before interventions, while final egress locks the intervention before the delivery request. The existing parent-first delivery migration does not make these consent writers parent-first.

Adding a customer or suppression-row lock only inside the current final marker would be unsafe: it would happen after parent/request/attempt locks and could create lock-order inversion or deadlocks with consent writers. The current writers themselves do not all share one ordering. A row lock on existing suppression rows also cannot prevent a concurrent insert (the phantom-row case).

## Proposed invariant

Treat final egress authorization and communication revocation as competing transactions with one explicit serialization point.

1. All relevant writers and final egress acquire the same transaction-scoped communication guard before taking lifecycle row locks. The guard must cover both the exact customer identity and the normalized recipient address used for matching suppressions.
2. Under that guard, final egress re-reads the request, opportunity, customer, recipient, connection, current consent/eligibility, and all active suppression matches. Any missing, ambiguous, mismatched, or inactive state fails closed.
3. All writers that can change consent, add/activate/clear a suppression, change the customer email, or cascade recovery cancellation must use the same guard protocol. This includes Shopify privacy/consent updates, HENVALT unsubscribe tokens, MailerSend unsubscribe/complaint/bounce/suppression webhooks, and operator suppression actions.
4. Only after those checks does the final transaction write the durable one-way egress marker. The marker commit is the linearization point: whichever transaction obtains the shared guard first is ordered first. If revocation wins, egress must fail. If egress wins and commits its marker first, a later revocation is ordered after that already-authorized attempt.
5. Keep the MailerSend HTTP request outside the database transaction. Do not hold database locks across network I/O. The existing UNKNOWN/ambiguous-outcome and no-blind-retry semantics remain in force.

## Implementation work required

- Inventory every writer of `customers.email_consent`, customer email, `email_suppressions`, opportunity status, delivery-request status, and intervention status.
- Choose and document one lock protocol that covers both customer identity and normalized email, including customers without a current suppression row. A dedicated guard row or a carefully namespaced transaction advisory lock may be suitable; select only after the writer inventory.
- Refactor the egress RPC and every revocation/suppression writer to acquire locks in one canonical order. Rework the current parent/request/attempt order as needed; do not bolt a late lock onto `mark_mailersend_provider_egress_started`.
- Re-read and compare immutable request/customer/connection identity after locks are held. Never trust the earlier preflight result as the final consent decision.
- Keep sender-envelope fingerprint, exact Shopify connection, claim token, fence epoch, lease expiry, retry generation, and global default-deny checks intact.
- Review all affected functions' owners, SECURITY DEFINER search paths, grants, and RLS/service-role boundaries.

## Required tests before a SQL patch can be considered

1. Eligible customer, no suppression: preflight and final authorization succeed.
2. Consent revoked after preflight: final authorization fails and no egress marker is written.
3. Matching suppression inserted after preflight: final authorization fails and no egress marker is written.
4. Suppression activated by email when customer_id is null: final authorization fails.
5. Customer email changes between preflight and final authorization: stale recipient fails closed.
6. Exact-connection mismatch and same-email cross-store customer fixtures cannot authorize one another.
7. Two-session PostgreSQL race: revocation obtains the guard first, commits, then final egress is rejected.
8. Two-session PostgreSQL race: final egress obtains the guard first, commits the marker, then revocation serializes after it; assert the documented linearization order.
9. Repeat the race for unsubscribe-token and MailerSend webhook suppression paths.
10. Existing claim/reaper, retry-generation, sender-profile, provider-interlock, and late-provider-result tests continue to pass.

The two-session tests must use separate database connections and explicit barriers; a single-session sequential test is not sufficient evidence of serialization.

## CI fixes included in this branch

- Deno type-check commands use `--node-modules-dir=auto` so Deno 2 can resolve the repository's npm dependency tree.
- The PostgreSQL fixture uses `\\ir ../supabase/migrations/...`, because psql resolves `\\ir` relative to the including script's directory.

These are source corrections only until GitHub Actions reruns and passes.

## Explicit non-actions

No SQL migration implementing this proposal was added. No production or staging database was accessed or modified. No live n8n workflow was exported or changed. No Shopify configuration, deployment, MailerSend request, email, charge, merge, or release was performed.
