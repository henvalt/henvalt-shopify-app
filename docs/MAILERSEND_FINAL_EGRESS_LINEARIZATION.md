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

## Follow-up billing entitlement and usage reservation review (2026-12-12)

The production pre-send billing trigger only runs on the `PENDING -> UNKNOWN` transition. The deployed legacy token RPC runs later, while the request is already `UNKNOWN`; it previously did not recheck the billing account. A billing cancellation could therefore commit after initial authorization but before final token release, and the legacy token RPC could still return a provider token.

The candidate migration now:
- Rechecks current account status (ACTIVE, or explicit PENDING test mode), the active 30-day recovered-fee cap, and the monthly email ceiling at the final token boundary.
- Creates `henvalt.mailersend_email_usage_reservations`, a tenant-owned, one-row-per-delivery-request usage reservation ledger. It stores only tenant/request IDs, state and timestamps; it does not store recipient addresses, message bodies or provider credentials.
- Adds `reserve_mailersend_email_usage_slot(uuid,uuid)`. It takes a tenant shared lock followed by a dedicated per-tenant usage-reservation advisory lock, rechecks billing entitlement and current usage, and atomically reserves one slot. Concurrent sends to different recipients therefore cannot both consume the same final monthly slot.
- Calls the reservation function in the final token RPC before the one-shot provider claim is committed.
- Counts active reservations plus legacy usage measurements that are not represented by an active reservation, avoiding double-counting after a delivery attempt is measured.
- Updates reservation state from `record_delivery_result`: ACCEPTED/DELIVERED/UNKNOWN consume the slot; a FAILED/REJECTED result releases it only when no earlier billable attempt exists for that request.
- Makes the result RPC acquire tenant eligibility and the usage-reservation lock before request-row mutation, so the usage measurement and reservation outcome are serialized against later sends.
- Makes `measure_billing_entry(uuid,numeric)` acquire the tenant eligibility lock before taking the revenue-ledger row lock and writing a billing measurement.

The PostgreSQL fixture now covers cancelled billing, recovered-fee cap and monthly email limit denials, reservation release/retry/consumption behavior, and a two-session race where two different recipients compete for a one-email monthly limit. These tests passed in candidate CI run #616 and remain candidate-only; no production migration has been applied.

**Fail-closed behavior:** if the provider handoff begins but no result is recorded, the reservation remains RESERVED and continues to consume a slot. This can require manual reconciliation after an ambiguous provider outcome, but it prevents the same remaining slot from being reused for a possible duplicate send.

**Privacy/retention note:** the new reservation table is operational billing-usage evidence, not a recipient profile. Its delivery-request reference is indirectly linkable to a customer, so it must be included in the customer-erasure retention matrix review; it must not be silently cascaded or exported as message content.

## Follow-up lock-order audit (2026-12-12)

A static lock-order review found that the candidate order-projection writer originally acquired the recipient key before the tenant eligibility key. The strict sender acquires tenant before recipient, so those two paths could deadlock. The candidate migration now acquires tenant first, then both old/new recipient keys in deterministic email order. A Node contract assertion covers this ordering.

The same review found that the v2 final-egress RPC acquired only the recipient key. That omitted serialization against tenant-wide controls (for example uninstall and sender-profile changes) and global jurisdiction policy changes. Its candidate patch now takes shared global eligibility, shared tenant, and recipient transaction locks in the same global → tenant → recipient order as the strict session-locked sender. The PostgreSQL fixture and Node contract now assert this order.

These candidate corrections were executed against the disposable PostgreSQL 17 production-shaped fixture on PR head cdd57c2883ae873194c9b8faa9b53f2089140d9a. CI run #616 passed, including the lock-order assertions and both PRODUCT_VIEWED/PAGE_VIEWED two-session races. This proves the disposable fixture behavior only; it does not prove Supabase Session Pooler capacity or the live n8n caller graph.

## Strict session-lock handoff candidate (2026-12-07)

A candidate implementation now exists in:

- `supabase/functions/henvalt-mailersend-delivery/index.ts`
- `supabase/functions/henvalt-mailersend-delivery/strict-handler.mjs`

It uses a pinned PostgreSQL session from the Supabase Edge Function runtime through Supabase's **Session Pooler**. Every deployment requires the custom secret `HENVALT_EGRESS_DB_URL` containing the Supabase shared Session Pooler connection string (port 5432) with `?sslmode=require`. The entrypoint now rejects URLs that omit explicit TLS enforcement, request `sslmode=prefer`/`disable`, use transaction-mode port 6543, or target the direct database host. This is intentional: the pinned `@db/postgres` driver defaults to TLS enabled but not enforced when `sslmode` is absent. The handler never falls back to `SUPABASE_DB_URL` or a transaction-mode pooler. The Edge Function opens one `Client` per invocation and calls `client.end()` after the handoff, so a failed explicit unlock cannot return a lock-bearing session to a reusable pool. Transaction-mode pooling is prohibited because it does not preserve session-level advisory locks. Supabase documents that session mode preserves session state, while transaction mode loses session-level advisory locks; it also warns that direct connections reserve one database connection per Edge isolate and can exhaust small project limits. It takes a shared global eligibility session lock (jurisdiction/country-registry), a shared tenant-level session lock, and an exclusive normalized-recipient session lock. The tenant lock lets independent sends run concurrently while tenant-wide changes wait; the global lock serializes changes to the non-tenant-scoped communication jurisdiction policy.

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

The production-lineage migration `20261207140000_production_mailersend_token_egress_lock.sql`
already contains the reservation lifecycle: one row per tenant/delivery request,
a dedicated tenant reservation advisory key, and `RESERVED`,
`CONSUMED`, and `RELEASED` states. The entitlement check counts reserved and
consumed rows plus usage measurements that are not already represented by a
reservation.

- Legacy v1 reserves in the same transaction as the token claim. A failed
  claim or credential release rolls the reservation back.
- Failed/rejected delivery results release a reservation only when there is no
  earlier measured attempt for that request.
- Accepted, delivered, or ambiguous/unknown outcomes consume the reservation.
  A consumed reservation cannot be reused for another send.
- The v2 final-egress function now takes the same reservation advisory lock
  before retry/lifecycle row locks, then reserves after validating the
  request, attempt, claim token, and lease. A denied egress marker releases
  the reservation in the same transaction.
- The usage-measurement trigger uses that same reservation lock. It does not
  try to upgrade v2's shared tenant eligibility lock to exclusive, avoiding a
  shared-to-exclusive advisory-lock upgrade deadlock.
- Production grants `service_role` direct DML on `billing_accounts`. Candidate
  migration 16000 adds a BEFORE trigger that takes the exclusive tenant
  eligibility lock for direct INSERT/UPDATE/DELETE, so a status/cap change
  cannot bypass the in-flight provider handoff boundary. The race suite now
  tests a direct `UPDATE henvalt.billing_accounts`, not only a control-plane
  RPC.
- The candidate PostgreSQL fixtures cover the reservation lifecycle, v2
  attempt-measurement path, and a two-session one-slot race where exactly one
  of two distinct requests may reserve the final slot.
- A race test found that a NULL `billing_accounts.activated_at` made the
  30-day usage window start at each call's own `now()`, hiding a just-created
  reservation from the next concurrent request. The candidate assertion now
  uses a stable calendar-month anchor when activation time is absent; activated
  accounts continue to use their activation-based 30-day window.

These tests passed in candidate CI run #616 on the disposable PostgreSQL 17 fixture. They remain candidate-only and do not constitute a production migration or live Session Pooler test.
Ambiguous provider handoffs remain conservatively reserved until a definitive
provider result or manual reconciliation. No provider request is made by the
tests.



## Read-only production direct-writer inventory (2026-12-12)

The live production grant inventory was queried read-only for the send-eligibility
and delivery tables.

- `service_role` has direct SELECT/INSERT/UPDATE/DELETE on
  `billing_accounts`; candidate migration 16000 now attaches the tenant
  eligibility lock trigger to this table.
- `service_role` has direct SELECT/INSERT/UPDATE/DELETE on
  `communication_jurisdiction_policies`; candidate migration 14000 attaches
  the global eligibility lock trigger.
- `service_role` has direct SELECT/INSERT/UPDATE/DELETE on
  `email_usage_measurements`; candidate migrations 14000/16000 attach the
  usage-reservation lock trigger.
- `service_role` has SELECT only on `country_code_registry`,
  `delivery_attempts`, `shopify_connections`, `tenants`, and
  `tenant_memberships` among the queried objects.
- No direct `service_role` DML grant rows were returned for
  `email_suppressions` or `delivery_requests`; their mutation paths are
  function-mediated in this inventory.
- `pixel_keys` does have direct `service_role` DML, but it is not an input to
  the MailerSend send-eligibility decision and remains a separate Shopify pixel
  security audit item.
- Before this candidate, no non-internal triggers were present on the queried
  production billing, jurisdiction-policy, country-registry, suppression, or
  email-usage tables. The candidate migrations therefore add new enforcement
  boundaries rather than relying on pre-existing triggers.

This is a scoped inventory of the queried objects, not a complete proof that
all privileged callers across the entire database follow the desired lock
hierarchy. The full writer/function inventory remains a pre-deployment blocker.
