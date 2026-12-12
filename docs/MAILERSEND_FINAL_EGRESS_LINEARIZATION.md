# MailerSend final-egress linearization review

Status: candidate architecture note only. No database, Edge Function, provider, or deployment changes are made by this document.

## Executive finding

There are two different delivery implementations in the repository:

1. **Deployed production baseline**: `supabase/audit-baselines/deployed-2026-11-22/henvalt-mailersend-delivery-v1.ts`. It calls `get_mailersend_token_for_delivery(uuid,uuid)`, receives a token, and then posts to MailerSend.
2. **Un-deployed refactor**: `supabase/functions/henvalt-mailersend-delivery/index.ts` + `handler.mjs`. It calls `claim_mailersend_delivery_v2`, then `begin_mailersend_delivery_egress_v2`, then posts to MailerSend.

These are not interchangeable. The deployed baseline does not execute the refactored claim/egress sequence.

## Critical lineage mismatch

The production-lineage candidate migration `20261207140000_production_mailersend_token_egress_lock.sql` patches `henvalt.get_mailersend_token_for_delivery(uuid,uuid)`.

The refactored `claim_mailersend_delivery_v2` implementation shown in `20261205180000_mailersend_delivery_claim_leases.sql` instead calls `henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)`.

Therefore PR #55's token-RPC patch protects the legacy deployed caller path it was designed for; it does **not**, by itself, protect the refactored v2 claim path. A future cutover must patch and test the exact helper invoked by the v2 claim function, or replace that credential-release path with a single reviewed authorization primitive. Do not infer protection from similarly named functions.

## What the refactored final fence does

The handler order is:

1. Load stored delivery identity.
2. Call `authorize_delivery_request`.
3. Validate the server-returned envelope.
4. Call `claim_mailersend_delivery_v2` (which releases the provider token and creates a fenced attempt).
5. Assert the envelope.
6. Call `begin_mailersend_delivery_egress_v2`.
7. If and only if that RPC returns true, call `POST https://api.mailersend.com/v1/email`.

The v2 egress RPC now acquires shared global-eligibility, tenant, and normalized-recipient transaction locks in that order before retry lease renewal (which itself locks intervention → request → background job), then checks the intervention, delivery request, and attempt claim token/epoch/lease, calls `mark_mailersend_provider_egress_started`, and records the attempt's egress-started state. This order avoids taking lifecycle locks before the recipient lock in the final-egress transaction. This is a durable, one-way authorization boundary.

However, the PostgREST RPC transaction commits before the handler starts the external HTTP request. No database row or transaction lock remains held across the network call. A consent/suppression/privacy update that commits after the egress RPC commits but before the HTTP request reaches MailerSend can therefore occur after the authorization boundary and before physical provider receipt.

## Correct guarantee to specify

The practical database-only contract should be an explicit **linearized send-start policy**:

- The final egress RPC and every consent, suppression, unsubscribe, and privacy writer affecting the same normalized recipient acquire the same tenant-scoped recipient lock.
- The egress RPC rechecks eligibility while holding that lock and atomically records the durable egress-start marker.
- A revocation writer that commits first makes the egress RPC reject.
- An egress-start transaction that commits first is treated as an already-authorized in-flight send; a later revocation prevents future sends but does not retroactively cancel that already-authorized attempt.
- The HTTP request may physically leave the Edge Function after the egress-start transaction commits. The system must not describe the marker as proof that MailerSend has already received the request.

This is a defensible ordering contract only if the complete set of relevant writers is proven to use the exact same lock key and lock order. The current v2 egress function must be inspected/updated to take that recipient lock itself; relying on the earlier token claim lock is insufficient because that lock is transaction-scoped and has already been released.

## Follow-up billing entitlement review (2026-12-12)

The production pre-send billing trigger only runs on the `PENDING -> UNKNOWN` transition. The deployed legacy token RPC runs later, while the request is already `UNKNOWN`; it previously did not recheck the billing account. A billing cancellation could therefore commit after initial authorization but before final token release, and the legacy token RPC could still return a provider token.

The candidate migration now:
- Adds `assert_mailersend_delivery_entitlement(uuid)`, checking current account status (ACTIVE, or explicit PENDING test mode), the active 30-day recovered-fee cap, and the monthly email measurement ceiling.
- Calls that helper in the final token RPC before its delivery claim.
- Acquires shared global and tenant transaction locks before the recipient lock inside the token RPC, matching the strict Edge handler's lock order.
- Makes `measure_billing_entry(uuid,numeric)` acquire the tenant eligibility lock before taking the revenue-ledger row lock and writing a billing measurement.

A current-state test fixture now checks cancelled billing, recovered-fee cap, and monthly email ceiling denials. These tests are source only until the PostgreSQL 17 fixture completes successfully.

**Remaining billing-cap limitation:** the monthly email check reads committed usage measurements but does not reserve capacity for an in-flight send. Concurrent sends to different recipients can both observe the same remaining slot while holding compatible shared tenant locks, before their post-send usage measurements are recorded. An atomic per-send usage reservation (or a verified result-recording handoff that records usage before releasing the tenant lock) is still required before the monthly cap is concurrency-safe. Do not treat the helper as proof that concurrent sends cannot exceed the cap.

## Follow-up lock-order audit (2026-12-12)

A static lock-order review found that the candidate order-projection writer originally acquired the recipient key before the tenant eligibility key. The strict sender acquires tenant before recipient, so those two paths could deadlock. The candidate migration now acquires tenant first, then both old/new recipient keys in deterministic email order. A Node contract assertion covers this ordering.

The same review found that the v2 final-egress RPC acquired only the recipient key. That omitted serialization against tenant-wide controls (for example uninstall and sender-profile changes) and global jurisdiction policy changes. Its candidate patch now takes shared global eligibility, shared tenant, and recipient transaction locks in the same global → tenant → recipient order as the strict session-locked sender. The PostgreSQL fixture and Node contract now assert this order.

These are source-level corrections only. The PostgreSQL fixture and race tests have not been executed; do not treat the lock-order design as proven until they pass against the disposable production-shaped schema.

## Strict session-lock handoff candidate (2026-12-07)

A candidate implementation now exists in:

- `supabase/functions/henvalt-mailersend-delivery/index.ts`
- `supabase/functions/henvalt-mailersend-delivery/strict-handler.mjs`

It uses a pinned PostgreSQL session from the Supabase Edge Function runtime through Supabase's **Session Pooler**. Every deployment requires the custom secret `HENVALT_EGRESS_DB_URL` containing the Supabase Session Pooler connection string (port 5432). The handler never falls back to `SUPABASE_DB_URL` or a transaction-mode pooler. The Edge Function opens one `Client` per invocation and calls `client.end()` after the handoff, so a failed explicit unlock cannot return a lock-bearing session to a reusable pool. Transaction-mode pooling is prohibited because it does not preserve session-level advisory locks. Supabase documents that session mode preserves session state, while transaction mode loses session-level advisory locks; it also warns that direct connections reserve one database connection per Edge isolate and can exhaust small project limits. It takes a shared global eligibility session lock (jurisdiction/country-registry), a shared tenant-level session lock, and an exclusive normalized-recipient session lock. The tenant lock lets independent sends run concurrently while tenant-wide changes wait; the global lock serializes changes to the non-tenant-scoped communication jurisdiction policy.

The candidate sequence is:

1. Read the stored normalized recipient without taking lifecycle row locks.
2. Acquire the shared global policy lock `henvalt:mailer-send-global-eligibility`, then `pg_advisory_lock_shared(hashtextextended('henvalt:mailer-send-tenant:' || tenant_id, 0))`, then `pg_advisory_lock(hashtextextended('henvalt:customer-communication:' || tenant_id || ':' || normalized_email, 0))` on that same PostgreSQL session. These are the exact keys used by the corresponding exclusive transaction locks.
3. Begin a short transaction, re-read the request identity, verify `from_email` exactly matches the active tenant `sending_identities.sender_reference`, and call the production legacy `get_mailersend_token_for_delivery(uuid,uuid)` RPC.
4. Commit the token RPC's durable one-shot `provider_claimed_at` claim.
5. Keep the session-level advisory lock held while the handler performs the bounded MailerSend HTTP request and reads its response.
6. Release the advisory locks and close the PostgreSQL client session. If the process/connection dies, PostgreSQL releases the session locks automatically; the already-committed one-shot claim prevents blind re-send.

This avoids holding a database transaction open over HTTP. The transaction is committed before network I/O, but the session-level advisory lock remains held. A writer using the matching transaction-level advisory lock cannot commit its consent/suppression/privacy change while the handler's PostgreSQL session remains alive and holds the lock. The handler also rejects a payload sender that differs from the exact active tenant sender identity. It caps the provider request at 8 seconds and uses a 3-second advisory lock wait timeout. If the Edge process or DB session dies after the HTTP request has begun, PostgreSQL releases the session lock automatically; the provider may still accept an already-transmitted request. That outcome is an already-authorized in-flight/ambiguous attempt, not a guarantee that provider receipt preceded revocation. The committed one-shot claim prevents blind re-send, and provider-event/manual reconciliation is required.

The candidate also extends lock coverage to the two allowlisted one-off test RPCs: preparation and retry reauthorization. The retry RPC can reset `provider_claimed_at`; without the shared lock it could reopen a request during an in-flight handoff. The writer inventory also identified pre-send request authorization, stale-intervention retry resets, failure resolution, order projection, order-attribution recovery stop, deferred payment reconciliation, direct customer-recovery suppression, eligibility-status updates, Shopify uninstall/disconnect, shop-level privacy deletion, recovery-preference changes, sender-profile and identity-suggestion changes, provider credential/sender-identity rotation, billing status/sync, and global jurisdiction policy/country-registry changes. The candidate migration now locks the recipient for customer-specific changes, takes the tenant key before order projection and deferred-payment batches (prelocking affected tenants in sorted order), uses a shared session-level tenant lock against exclusive tenant-level writers, and adds global policy/country-registry triggers that take the exclusive global eligibility key. Multiple sends may hold shared global-eligibility/tenant locks concurrently; policy and tenant control changes wait for active handoffs.

**Current state:** candidate code and PostgreSQL race coverage only. The deployed production Edge Function remains version 1, and the candidate migration/writer patches have not been applied. A complete writer inventory and connection-capacity review are still required before this can be called a pass. The session lock only serializes writers that acquire the shared key; any eligibility-changing writer that does not use it remains a bypass.

## If policy requires no provider request after revocation commit

A strict physical-egress guarantee is stronger than a PostgREST RPC can provide. The authorization lock would need to remain held until the provider request has been handed off, for example through a trusted egress service with a dedicated PostgreSQL session/advisory session lock held over a bounded HTTP operation. A normal Supabase REST RPC cannot preserve one PostgreSQL session lock across separate calls. Holding a database transaction open over an external network request also introduces connection exhaustion, long-transaction, timeout, and failure-recovery risks and must not be improvised inside the current Edge Function.

Provider-side cancellation or a provider-supported idempotent send lease could offer another route, but must be verified against actual MailerSend capabilities before relying on it.

## V2 route boundary

The strict session-lock Edge Function in this candidate is specifically the production v1 legacy token-returning path. The separate v2 handler/RPC path still has a transaction-scoped final-egress lock that releases when its RPC commits; it does not hold a PostgreSQL session lock through the provider HTTP request. Do not route production delivery to the v2 path or retire legacy callers until an equivalent v2 session-lock handoff is implemented and the active n8n graph is verified.

## Required acceptance tests before any cutover

1. Prove the deployed baseline hash and active production version; do not deploy the repository refactor merely because it exists.
2. Test the exact credential helper called by the selected delivery handler. For v2 this currently means `get_mailersend_token_for_delivery_legacy_v1`, not merely `get_mailersend_token_for_delivery`.
3. Run two-session races for consent revocation, suppression, unsubscribe, privacy erasure, and recipient/email mutation against the **final egress RPC**, not only against token claim.
4. Assert both serial orders: revocation-first rejects egress; egress-start-first creates one authorized in-flight attempt and later revocation blocks subsequent attempts.
5. Assert that a rejected or unavailable final fence makes zero provider HTTP calls.
6. Assert that once the durable egress marker exists, transport ambiguity is never blindly retried as a new send.
7. Verify the n8n caller inventory and cutover order before changing the deployed Edge Function or retiring legacy RPCs.
8. Run the complete production-lineage migration acceptance against a verified schema/ledger clone before proposing any live migration.

## Release boundary

This review is not production approval. Keep PR #55 draft and isolated from `main`. Do not apply its migration, deploy the refactored Edge Function, alter n8n, or call MailerSend as part of this candidate review.


## Caller-lineage findings (2026-12-07)

- The v2 Edge handler calls `claim_mailersend_delivery_v2`, which internally calls `get_mailersend_token_for_delivery_legacy_v1` to retrieve a credential and create an attempt. That helper is distinct from production's deployed legacy `get_mailersend_token_for_delivery` RPC patched by the production-lineage candidate.
- The v2 claim RPC's credential return is not itself the final send authorization. The handler must still call `begin_mailersend_delivery_egress_v2`; the recipient lock and final eligibility recheck there determine whether it may proceed to the MailerSend HTTP request.
- The sanitized HENVALT_DELIVERY snapshot in `n8n/fixtures/henvalt-delivery-active-2026-11-21.sanitized.json` has 62 nodes and records a legacy `record_delivery_result` call, plus a one-off test-send route. Its serialized metadata says `active: false`; it is evidence of a workflow shape, not proof of the currently active production graph.
- The edge-only staging candidate in `n8n/candidates/HENVALT_DELIVERY_edge_only_staging_candidate_2026-12-05.json` calls the v2 result RPC `record_mailersend_delivery_result_v2`, but its metadata also says `active: false`.
- The connected n8n workflow read failed internally during this review, so the actual currently active workflow and its complete caller graph remain unverified.

**Cutover gate:** do not apply the legacy-RPC retirement migration or assume production uses the v2 result contract until the live HENVALT_DELIVERY graph is read and verified to call the v2 Edge Function and v2 result RPC, and the one-off route is confirmed disabled or separately authorized. The repository snapshots alone do not satisfy that gate.


## Atomic monthly email-slot reservation (2026-12-12)

The previous final-entitlement helper checked committed `email_usage_measurements`
only. Because multiple sends to different recipients hold compatible shared
tenant locks, they could all observe the same final monthly slot before any
post-attempt measurement was written.

Candidate migration
`20261207160000_mailersend_monthly_email_reservations.sql` adds a
tenant/request-keyed reservation table. The reservation helper takes a short
`billing_accounts FOR UPDATE` lock, rechecks current billing entitlement and
the count of measured usage plus active reservations, then inserts one
reservation in the same transaction as the final authorization boundary.

- Legacy v1 token release reserves the slot before claiming the delivery
  request. If the claim or token release fails, the transaction rolls back the
  reservation.
- V2 final egress reserves after identity/lifecycle validation and before the
  durable egress marker. If that marker denies, the reservation is removed in
  the same transaction.
- When an attempt usage measurement is inserted, an AFTER INSERT trigger marks
  the corresponding reservation `CONSUMED`. The persisted measurement then
  counts in place of the reservation, avoiding double counting.
- A reservation with no corresponding usage measurement remains `RESERVED`.
  This is deliberately conservative for ambiguous provider handoffs; it can
  temporarily consume a slot until manual reconciliation.
- Repeated authorization for the same request in the same cycle is idempotent.
  A new request cannot reuse that reservation.

The production-shaped PostgreSQL fixture now applies the reservation migration
after both the v1 and v2 egress candidates. SQL acceptance tests cover the
one-slot ceiling, consumption by an attempt measurement, and idempotent replay.
A two-session shell race starts two distinct requests against a one-email limit
and expects exactly one reservation to succeed. These tests are source only
until the candidate workflow completes successfully.

This does not prove the full production delivery pipeline is correct. The
active n8n caller graph, deployed handler cutover, reservation reconciliation
for ambiguous sends, and disposable PostgreSQL workflow must still be verified.
