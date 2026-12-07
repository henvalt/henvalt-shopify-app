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

## Additional writer-inventory findings (2026-12-07)

The checked-in HENVALT_INGEST route snapshot records an active mutation node named `Upsert Customer` calling `upsert_customer`, in addition to the explicit `Upsert Customer Consent` node calling `apply_shopify_email_consent_update`. The former is a required writer to inspect because it may change the customer email or consent used by delivery authorization. The snapshot is dated 2026-11-24 and is a historical read-only workflow snapshot, not proof of the currently active n8n version.

The repository migration tree at this candidate SHA does not contain the definition of `henvalt.upsert_customer` (nor a complete current database schema dump). Consequently, the exact columns changed, row-lock behavior, and all external callers of that RPC cannot be verified from this repository alone. Do not implement a guard migration until the deployed function definition and current workflow export are obtained and reconciled. The same limitation applies to any operator-side suppression or customer-edit path not represented in the checked-in migration history.

The checked-in webhook ingress Edge Function only forwards authenticated webhook payloads to the durable ingress RPC; the workflow snapshot separately lists customer and consent mutation RPCs in its processing route. The browse candidate query is read-only and filters on existing consent; it is not itself a consent writer.

This narrows the known writer inventory but does not close it. Required next evidence: current deployed definitions for `upsert_customer`, `apply_shopify_email_consent_update`, `suppress_customer_recovery`, and `process_mailersend_webhook_event`; current HENVALT_INGEST export/version; and any dashboard/operator RPC that changes customer email or suppression state.

## Read-only live Supabase reconciliation (2026-12-07)

Read-only catalog/function inspection was performed against the connected Supabase projects. No database writes or migrations were executed.

### Production project

- Project `henvalt` was reported `ACTIVE_HEALTHY`.
- Its migration history currently ends at `20261114174204_fix_mailersend_token_browse_case_expression`.
- The production catalog does **not** contain the candidate `begin_mailersend_delivery_egress_v2`, `mark_mailersend_provider_egress_started(uuid,uuid)`, `build_mailersend_delivery_envelope`, or `assert_mailersend_delivery_envelope` functions.
- The deployed production send authorization still includes the older `authorize_delivery_request` and `get_mailersend_token_for_delivery` path. Therefore the PR #54 candidate egress implementation is not production evidence and has not been deployed there.

### Staging project

- Project `henvalt-integrated-staging` was reported `ACTIVE_HEALTHY`.
- Its migration history currently ends at `20261129045513_delivery_retry_credential_lease`.
- It has a legacy `mark_mailersend_provider_egress_started(uuid,uuid)` and retry overload, but does **not** have `begin_mailersend_delivery_egress_v2`, `build_mailersend_delivery_envelope`, or `assert_mailersend_delivery_envelope`.
- Its live function body checks parent/request lifecycle and the provider interlock, but does not re-read customer consent, live customer email, or active suppression matches at the final egress marker.
- The staging `upsert_customer`, `apply_shopify_email_consent_update`, `process_mailersend_webhook_event`, and `unsubscribe_customer_by_token` source hashes were read and compared. `upsert_customer`, Shopify consent writer, and unsubscribe writer match production source hashes; the MailerSend webhook processor differs between the projects.
- The staging consent writer locks the customer, calls `upsert_customer`, may clear or insert suppression rows, then updates opportunities, delivery requests, interventions, and sequences. The shared `suppress_customer_recovery` routine likewise updates opportunities, delivery requests, then interventions.
- Staging has no user-defined triggers on `email_suppressions`; customer triggers inspected relate to Shopify connection identity and propagation, not consent serialization.

### Confirmed writer inventory in the connected database

1. `upsert_customer`: updates customer email and all channel consent columns; it does not acquire a communication guard.
2. `apply_shopify_email_consent_update`: updates consent, inserts or clears suppressions, and cascades recovery state.
3. `process_mailersend_webhook_event`: inserts/activates suppressions for hard bounce, unsubscribe, spam complaint, and suppressed events; for unsubscribe/spam complaint it also sets customer email consent false and cascades recovery.
4. `unsubscribe_customer_by_token`: locks token and customer rows, sets email consent false, inserts a suppression, then cascades recovery.
5. `suppress_customer_recovery`: updates opportunity, delivery request, intervention, and sequence states in that order.
6. The active n8n workflow definitions could not be fetched in this pass: both workflow search and direct details requests returned connector internal errors. The checked-in HENVALT_INGEST snapshot is historical and cannot prove the currently active callers of `upsert_customer`.

### Consequence

The earlier design proposal was scoped too narrowly to the PR #54 candidate final marker. The connected staging database is behind that candidate migration set, and production is substantially further behind staging. Before a fix can be safely designed or deployed, the exact target release lineage must be reconciled: repository branch/migrations, staging schema, production schema, and current n8n active versions. Do not apply PR #54 migrations to either database as a shortcut. The shared guard must be added to every deployed customer/consent/suppression writer and the matching final egress function in the same target schema lineage, then tested with separate PostgreSQL sessions.

## Repository release-lineage finding (2026-12-07)

The GitHub repository's default branch is `main`, whose latest repository metadata update is 2026-11-12. Its tree contains only 14 Supabase migration files, with the latest dated 2026-11-16. PR #54 is based on `safety/shopify-canonical-lineage-fixture-2026-12-06`, whose tree contains 78 migration files and includes candidate migrations through 2026-12-06. The two database projects' recorded histories are different again: production history ends 2026-11-14, and integrated staging history ends 2026-11-29 (including a baseline migration set).

This is not a normal small PR against the default branch. The safety branch is a separate schema/release lineage, and neither live project's migration history proves that all 78 safety-branch migrations have been applied in order. Do not retarget or merge PR #54 to `main`, and do not replay the safety-branch migration directory against either live database, until a reviewed baseline/upgrade plan reconciles the full schema, migration ledger, function definitions, and data compatibility. The candidate CI pass validates the safety-branch candidate only; it is not evidence that the default branch or either live database is deployable from it.

### Additional opt-out path found in live function inventory

A full catalog scan of deployed routine bodies found another opt-out writer: `process_mailersend_inbound_reply`. In staging (and present in production's routine inventory), it handles customer reply opt-out by setting `customers.email_consent=false`, inserting an active `email_suppressions` row, and calling `suppress_customer_recovery`. It must participate in the same guard protocol. Staging also exposes `upsert_customer_fenced`, which delegates to `upsert_customer`; the wrapper is a replay-lease fence, not a communication-eligibility lock.

The database function inventory therefore includes the inbound-reply opt-out path in addition to Shopify consent, MailerSend webhook suppression, unsubscribe-token, and general customer upsert. A complete application-level inventory still requires the current active n8n export and any external dashboard/operator callers; database routine scans cannot prove the current workflow graph or external callers.

### Exact migration ledger counts

A second read-only listing confirmed the migration ledgers contain:
- Production database: 178 recorded migrations, first version 2026-10-14, latest 2026-11-14.
- Integrated staging database: 63 recorded migrations, baseline begins 2026-11-26, latest 2026-11-29.
- GitHub `main`: 14 migration files.
- PR #54 safety base: 78 migration files.

These counts are not directly comparable as a simple missing-migrations delta because the production ledger uses a different historical version sequence and staging begins from a generated baseline. They establish that no safe linear replay or cherry-pick assumption is justified. The next engineering artifact should be a schema-object reconciliation (tables/columns/enums/indexes/constraints/functions/triggers/policies/grants) against both database projects and the exact Git commit intended for release.


## Live schema-object reconciliation — first-pass catalog delta (2026-12-07)

A second read-only catalog pass was run directly against both connected databases, scoped to the application schema `henvalt`. It inspected relation catalogs, column metadata, constraints, indexes, triggers, RLS flags, policies, enum labels, function signatures/definitions, SECURITY DEFINER flags, function configuration/search paths, owners, and ACLs. No SQL was written.

### Confirmed structural delta: production vs integrated staging

| Catalog item in `henvalt` | Production | Integrated staging |
|---|---:|---:|
| Tables / partitioned tables | 41 | 49 |
| Columns | 464 | 558 |
| Constraints | 206 | 258 |
| Indexes | 173 | 216 |
| Non-internal triggers | 5 | 38 |
| RLS policies | 32 | 32 |
| Functions | 123 | 206 |

All inspected application tables had RLS enabled and FORCE ROW LEVEL SECURITY disabled in both projects. This is a catalog fact, not proof that every function is safe: SECURITY DEFINER routines can bypass ordinary caller RLS depending on owner and execution context, so their owners, search paths, ACLs, and bodies remain part of the review.

### Eight staging-only tables

The following eight tables exist in integrated staging but not production:

- `billing_measurement_credit_offsets`
- `delivery_generation_incidents`
- `delivery_retry_commands`
- `delivery_retry_jobs`
- `email_usage_reservation_events`
- `email_usage_reservations`
- `provider_send_control`
- `provider_send_control_events`

The table-name inventory showed the production application tables as a subset of staging's table inventory. This is not evidence that staging is a complete production upgrade target: its extra objects and newer column/trigger behavior need a reviewed migration/data compatibility plan.

### Relevant column-level differences

The customer and delivery lifecycle structures are not equivalent:

- Staging `customers` has `shopify_connection_id`; production does not.
- Staging `delivery_attempts` has `shopify_connection_id`; production does not.
- Staging `delivery_requests` has `generation_number`, `provider_egress_started_at`, and `shopify_connection_id`; production does not.
- Staging `recovery_interventions` has `delivery_frozen_at`, `delivery_freeze_reason`, and `shopify_connection_id`; production does not.

These differences affect exact-connection lineage, delivery generation/fencing, and send-freeze semantics. They are not safe to paper over by applying only the final-egress patch.

### Trigger delta

Production has five non-internal triggers in `henvalt`. Integrated staging has 38. Staging includes, among other protections, immutable Shopify-connection identity guards and connection-scope propagation on canonical events, checkouts, customers, delivery attempts/requests, opportunities, and orders; delivery-request generation monotonicity and provider-send interlock; append-only guards for delivery-generation and email-usage reservation ledgers; and email-usage reservation synchronization.

Production does not currently expose this staging trigger set in the inspected catalog. This is a major release-lineage delta, not a cosmetic difference. In particular, production's older five-trigger inventory cannot be assumed to enforce staging's connection identity, generation, provider interlock, or reservation invariants.

### Function inventory delta and candidate presence

Production has 123 `henvalt` functions; staging has 206. The candidate final-egress function `begin_mailersend_delivery_egress_v2` is absent from both. Staging has `assert_mailersend_delivery_envelope` and both legacy/retry overloads of `mark_mailersend_provider_egress_started`; production has none of those candidate/staging marker functions. The production path remains on its older authorization/token functions.

The inspected customer and opt-out routine definition hashes match across both projects for `upsert_customer`, `apply_shopify_email_consent_update`, `process_mailersend_inbound_reply`, `suppress_customer_recovery`, and `unsubscribe_customer_by_token`. The deployed `process_mailersend_webhook_event` definition differs between production and staging. Staging additionally has `upsert_customer_fenced`, but production does not. This reinforces that the webhook writer must be reviewed separately per environment; a source fix cannot be assumed identical across both deployments.

### RLS and ACL review status

The catalog pass confirmed 32 policies in each project and RLS enabled on every inspected application table, with FORCE RLS disabled. The sampled security-definer customer/opt-out routines were owned by `postgres` and had EXECUTE grants to `service_role` (with `is_tenant_member` also granted to `authenticated`). No grant changes were made.

This pass is a first-pass structural inventory, not yet a complete signed-off ACL/policy equivalence audit. The next reconciliation slice must compare every policy expression, enum label, constraint/index definition, function ACL/search_path/owner and extension dependency against the exact intended release commit. The complete catalog output is too large to treat raw table counts as proof of semantic equality.

### Release decision from this delta

- Do not deploy the staging migration set to production as a single jump.
- Do not apply PR #54 candidate migrations to either live database.
- Do not write the shared communication guard against the production schema until its required identity/generation/interlock structures and all current writer call paths have an explicit, reviewed upgrade design.
- The next safe implementation target remains isolated GitHub tests and a migration/release reconciliation plan. Any database write, migration, workflow activation, provider enablement, or outbound send remains outside this work and requires separate explicit approval.


## Policy, enum, extension and SECURITY DEFINER reconciliation — 2026-12-07

A further read-only comparison was run against both live `henvalt` schemas.

### Exact matches confirmed

- All 32 RLS policies have the same aggregate canonical hash in production and staging: `ab103c284f783674c78b7605d5a864af`. This compares table, policy name, role list, command, USING expression, and WITH CHECK expression.
- All 14 application enum types have the same aggregate labels/order hash: `14f5da8477bfe0f28a608c2f217cd125`.
- Both environments report the same four core role attributes for `anon`, `authenticated`, `postgres`, and `service_role`; the service role has BYPASSRLS in both (expected for Supabase service-role operations, but it makes SECURITY DEFINER/RPC ACL boundaries important).
- Every inspected SECURITY DEFINER function in both environments is owned by `postgres` and has an explicit `service_role` EXECUTE grant. No inspected SECURITY DEFINER function lacked a configured search_path.

### Environment-specific differences

- `supabase_vault` is version 0.3.1 in production and 0.3.2 in staging. Other listed extensions and versions match in this inventory.
- Production has 118 SECURITY DEFINER functions; staging has 197.
- Staging has 38 SECURITY DEFINER functions configured with an empty search_path (`search_path=""`). The names are primarily fenced Shopify replay/worker routines, plus a few related routines. An empty path is not itself a vulnerability; it prevents implicit schema resolution. These functions must be reviewed for explicit schema qualification and dependency behavior before a release plan is finalized.
- Production has no SECURITY DEFINER routines with empty search_path in the same inventory.
- Function definitions, ACLs, owners, and search_path settings have not yet been fully hash-compared across every common signature. The count/hash comparisons above do not substitute for that full review.

### Interpretation

The equal RLS-policy and enum hashes are useful evidence that these specific security and type surfaces are aligned despite the broader table/trigger/function drift. They do not make the databases equivalent. The Vault extension version difference and the 79-function SECURITY DEFINER count gap are explicit environment differences to account for in any upgrade/baseline plan.

The n8n connector was retried read-only during this pass; both workflow search and detail retrieval again failed internally. Active workflow graphs, node versions, credentials assignments, and live caller inventory remain unverified. No workflow was executed or modified.
