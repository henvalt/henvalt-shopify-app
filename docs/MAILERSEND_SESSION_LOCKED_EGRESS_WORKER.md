# MailerSend session-locked egress worker (candidate)

Status: candidate implementation only. Not deployed, not connected to production, and not approved for migration application.

## Why this exists

The existing PostgREST sequence commits the final egress RPC before the Edge Function sends the HTTP request. A transaction advisory lock is therefore released before the provider handoff. The worker in this candidate keeps a PostgreSQL **session-level** advisory lock open on the same backend connection while it performs the MailerSend HTTP request.

Both lock keys are byte-for-byte aligned with the corresponding SECURITY DEFINER writer helpers:

```text
henvalt:customer-communication-customer:<tenant UUID>:<customer UUID>
henvalt:customer-communication:<tenant UUID>:<lower(trim(recipient_reference))>
```

PostgreSQL's `hashtextextended(key, 0)` yields the bigint used by the session-level worker locks and transaction-level writer locks.

## Customer identity lock

Email-only locking is not sufficient when a customer's email address changes concurrently with a consent revocation or privacy erasure. The candidate therefore uses two advisory-lock keys in one global order:

1. `henvalt:customer-communication-customer:<tenant>:<customer-id>`
2. `henvalt:customer-communication:<tenant>:<normalized-email>`

The Worker reads the delivery recipient, customer ID, and current customer email through the narrow egress identity wrapper. It rejects the delivery unless the stored recipient still equals the customer's current email, acquires the customer session lock first and the recipient session lock second, then re-reads all three values under both locks. Both session locks remain held through the bounded MailerSend HTTP handoff.

Customer upsert, Shopify consent update, privacy erasure, unsubscribe, inbound-reply, provider suppression, legacy token authorization, and v2 final-egress paths acquire the customer lock before the recipient lock whenever a customer identity is known. Multi-customer privacy locks are acquired in sorted customer-ID order. The v2 final-egress function independently rechecks that the delivery recipient still matches the current customer email after both transaction locks are held.

## Required runtime topology

- Cloudflare Worker using the existing Cloudflare account (candidate source: `cloudflare/mailersend-egress-worker.js`).
- Supabase **shared session pooler** connection on port `5432`. The connection must remain pinned to one backend for the whole provider handoff.
- Do not use Supabase transaction pooler port `6543`.
- Do not use Cloudflare Hyperdrive for this lock: Hyperdrive uses transaction pooling and explicitly does not support session-level advisory locks.
- Dedicated DB login `henvalt_mailersend_egress`, with USAGE only on the isolated `henvalt_egress` schema and EXECUTE on three narrow SECURITY DEFINER wrappers. No USAGE on `henvalt`, no direct table grants, no direct writes, no Vault access, and no postgres superuser credential.
- HMAC-authenticated requests from the Supabase Edge Function. The shared signing secret must exist only as Worker/Edge Function secrets.

## Worker order

1. Verify method, body size, HMAC signature, and timestamp.
2. Open one PostgreSQL session-pooler connection.
3. Call `henvalt_egress.get_mailersend_delivery_recipient_for_egress` to read the normalized recipient, customer ID, and current customer email for the exact tenant/request.
4. Begin a short authorization transaction and acquire the customer advisory lock first, then the normalized recipient advisory lock, on that same session.
5. For the legacy path, call `henvalt_egress.get_mailersend_token_for_delivery`; for v2, call `henvalt_egress.begin_mailersend_delivery_egress_v2` on the same session. The v2 SECURITY DEFINER wrapper sets the service-role claim transaction-locally after checking `session_user`.
6. Send to MailerSend only if the authorization function succeeds.
7. Commit the authorization transaction before network I/O; the session-level lock survives that COMMIT. Keep it until the provider responds or the bounded transport attempt fails.
8. Explicitly unlock and close the session in `finally`. Closing the database session also releases any remaining session locks.

The nested transaction-level advisory lock inside the existing SECURITY DEFINER functions uses the same key on the same PostgreSQL backend. This must be proven by the PostgreSQL 17 acceptance test before any cutover.

## Concurrency contract

- If consent withdrawal, suppression, unsubscribe, or privacy erasure acquires the transaction lock first, the worker waits. After the writer commits, the worker acquires the lock and the authorization RPC must reject. No provider request is made.
- If the worker acquires the session lock first, the writer cannot commit the revocation while the provider handoff is in progress. The writer proceeds only after the provider response/transport timeout and lock release.
- This establishes a single serialized order between communication-identity writes and the provider handoff. It is stronger than the old “database marker committed, then HTTP later” ordering.
- A transport timeout remains ambiguous. The worker returns an ambiguous outcome and never retries the same attempt. A provider may have accepted a request even when the client did not receive its response; reconciliation remains mandatory.

## Live Supabase read-only audit (2026-12-07)

- The production `henvalt-mailersend-delivery` Edge Function is active at version 1. Its deployed source obtains the provider token through the legacy PostgREST RPC and then POSTs directly to MailerSend.
- The integrated staging `henvalt-mailersend-delivery` Edge Function is active at version 3. It calls the database egress marker but still POSTs directly to MailerSend from the Edge Function.
- Neither deployed function uses the session-held Worker. No Edge Function deployment or database migration was performed during this audit.
- Production migration history is behind the candidate branch (latest recorded migration in the read-only query: 2026-11-14); staging is further ahead (latest recorded migration: 2026-11-29). Both databases lack `henvalt.lock_customer_communication_identity` and `henvalt.begin_mailersend_delivery_egress_v2`; staging has the older provider-marker and retry-credential functions.
- The 2026-12-07 identity-lock migration now prefers `get_mailersend_token_for_delivery_legacy_v1` when the provider-interlock migration has renamed the original function, and falls back to the pre-rename two-argument function for isolated backfill fixtures. This matches both the migration lineage and the currently deployed staging schema.

## Caller inventory (candidate source scan, 2026-12-07)

- A source scan across the candidate branch's Cloudflare workers, Supabase Edge Functions, n8n workflow fixtures/builders, and SQL migrations found the only `POST https://api.mailersend.com/v1/email` implementation in this new egress Worker.
- `supabase/functions/henvalt-mailersend-setup/index.ts` calls MailerSend's domains API with GET to verify/configure a sender; it is not an email-send path.
- The frozen deployed v1 audit baseline `supabase/audit-baselines/deployed-2026-11-22/henvalt-mailersend-delivery-v1.ts` still contains the old direct provider POST. It is intentionally immutable evidence, not a safe implementation.
- The historical sanitized `HENVALT_DELIVERY` fixture's normal send node and one-off test node both call the Supabase delivery Edge Function, not MailerSend directly. The fixture itself has `active:false`; it is not proof of the current live workflow.
- The n8n connector could not return the current live `HENVALT_DELIVERY` graph during this audit. Therefore, the actual active graph and any unexported caller remain unverified. Do not retire legacy RPCs or claim the production cutover complete until the live graph is read.

## Required integration before blocker 1 can pass

1. The candidate v2 handler now delegates its final fence and provider POST to the Worker; the isolated v2 staging entrypoint is present. Verify this path in staging.
2. A deployable legacy-v1 staging entrypoint now replaces the old PostgREST-token-then-direct-POST sequence with the Worker. It is not yet deployed, and the currently deployed production v1 function remains unchanged.
3. Verify no other code path can POST to `https://api.mailersend.com/v1/email`.
4. Apply the role migration only after production schema/ledger lineage is reconciled; set a fresh role password outside Git and store only the session-pooler URL and HMAC secret in Cloudflare/Edge secrets.
5. Deploy a separate staging Worker and Edge Function version, then run the two-session PostgreSQL race tests plus no-send/denied-fence HTTP tests.
6. Verify the actual deployed Worker version and actual deployed Edge Function source. No production cutover until every item is evidenced.

## Why this Worker uses a direct session connection

Cloudflare Workers support direct outbound TCP and the `node-postgres` driver. Hyperdrive is deliberately not used here: its pooler is transaction-mode and does not support PostgreSQL session-level advisory locks. The egress guarantee depends on retaining the same database session while the provider HTTP request is in flight, so this Worker uses the Supabase session pooler instead. This trades some connection setup latency for correct lock lifetime.

## Staging connection configuration

- Use the Supabase shared **session** pooler connection string on port `5432`, database `postgres`, with the username format `henvalt_mailersend_egress.<project-ref>`. Do not use transaction-pooler port `6543`.
- Store the full connection string only as the Worker secret `DATABASE_URL`; do not commit it or place it in Edge Function source.
- The Worker strips connection-string SSL query parameters that can override node-postgres TLS settings, then explicitly sets `rejectUnauthorized: true`. If the project uses a Supabase-specific root CA, set `DATABASE_CA_CERT` to the PEM certificate; the Worker passes it as the TLS trust anchor. The only test-only exception is the local PostgreSQL fixture with `RUNTIME_ENV=test` and `DATABASE_SSL=disable`.
- Connection attempts and statements are bounded; connection/pool exhaustion returns a pre-provider failure and must not trigger an email send.

## Important limits

- The candidate v2 handler is wired to the Worker, and isolated v1/v2 staging Edge Function entrypoints are present. The production v1 function is not yet replaced; its frozen deployed baseline still shows the old direct MailerSend POST.
- The role migration preflights the legacy token RPC, v2 final fence, and provider-egress marker as SECURITY DEFINER functions. It creates an isolated schema with three narrow wrappers and no direct access to the application schema. Verify exact production function ownership, EXECUTE checks, and body behavior before applying.
- The worker requires a Supabase session-pooler URL on port 5432. The URL and role password are operator-provisioned secrets; this PR contains neither. The dedicated login can call only the three wrappers in `henvalt_egress` and has no `USAGE` on `henvalt`.
- No live database, Cloudflare Worker, Edge Function, provider, or email operation was performed.
