# HENVALT coordinated launch hardening — source verification
Date: 2026-12-05

Status: candidate-branch source review. This document records repository evidence only. It is not a production audit, deployment approval, or release authorization.

## Baseline and isolation

- Repository: `henvalt/henvalt-shopify-app`
- Integration branch: `integration/henvalt-launch-hardening-2026-12-05`
- Starting commit: `b4d88a124b0940a94927ab258bf68c233eaced41`
- The branch was created from that exact commit.
- PRs #40, #42, #45 and #52 were rechecked on 2026-12-05; all were open, draft and unmerged.
- No merge, deployment, production migration, provider request, credential access, or merchant message was performed.

## Existing delivery-generation implementation to preserve

The baseline already contains a delivery-generation model. It is not appropriate to create a parallel generic `delivery_attempts` state machine without first reconciling it with the existing tables and RPCs.

Relevant candidate migrations:
- `202611230002_delivery_generation_schema_and_retry_rpc.sql`
- `202611230003_delivery_provider_egress_fence.sql`
- `202611230004_delivery_lifecycle_parent_first_lock_order.sql`
- `202611230005_disable_legacy_one_off_delivery.sql`
- `202611230006_late_provider_acceptance_incidents.sql`
- `202611230007_mailersend_webhook_generation_routing.sql`
- `202611240001_delivery_retry_generation_jobs.sql`
- `202611250001_billing_egress_final_authorization.sql`

Verified source behavior in the baseline:
1. `delivery_requests.generation_number` is immutable.
2. `provider_egress_started_at` is a one-way marker. Once set, that request cannot be retried as a new generation.
3. Retry-generation creation requires trusted pre-provider failure evidence, a released quota reservation, a matching append-only release event, and no provider evidence.
4. Late MailerSend acceptance is handled separately from ordinary terminal result recording. It can freeze the intervention, append an incident, and consume a previously released reservation.
5. The egress fence locks the recovery intervention before the delivery request, verifies the current generation and global send interlock, then writes the one-way marker.

These are candidate repository semantics. The migrations themselves label this work candidate-only and not for production application before coordinated verification and approval.

## Current handler protocol and PR40 incompatibility

Baseline handler: `supabase/functions/henvalt-mailersend-delivery/handler.mjs`.

The handler:
- supports retry-job identity and calls `renew_delivery_retry_job_lease` before credential claim for retry deliveries;
- obtains the provider credential through `get_mailersend_token_for_delivery`;
- checks the supplied envelope against stored authorization through `assert_mailersend_delivery_envelope`;
- invokes `mark_mailersend_provider_egress_started` with retry-job fencing arguments when applicable;
- only then calls MailerSend;
- distinguishes pre-provider failures from provider-stage outcomes.

PR40 (#40) is based on `5ecc7c9e3a30dcd57d28dbd0a031843a53c49f75`, not on the integration baseline. Its head is `a101af7a215b6ed241e1dde2d1c278cf6b3c2121`. The PR adds four files and proposes a replacement Edge Function in `security/candidate-edge-functions/henvalt-mailersend-delivery/index.ts`.

The PR40 candidate is not a drop-in replacement:
- it calls `authorize_delivery_request` itself, while the inspected delivery workflow snapshot already has an `Authorize & Context` node before the Edge Function; the authorization RPC changes a PENDING request to UNKNOWN, so a second authorization attempt is incompatible with the ordinary path;
- it does not preserve `renew_delivery_retry_job_lease` or the retry-job/generation arguments passed to the egress fence;
- it does not preserve the existing generation-aware retry protocol;
- its source-level tests do not establish compatibility with the complete active workflow or the existing database migrations.

Do not merge or cherry-pick PR40 wholesale. Port its intent (server-owned message envelope) into the existing generation-aware handler only after the active workflow and RPC ownership are reconciled.

## Workflow evidence and limitations

The repository contains sanitized n8n workflow fixtures and a delivery-generation integration audit. That audit records an active `HENVALT_DELIVERY` workflow with 62 nodes and version `621ae6ce-a006-4fed-a70e-acf774c360fb`. It identifies:
- normal delivery: `Authorize & Context` → `henvalt-mailersend-delivery` → result classification → `record_delivery_result`;
- provider webhook: signature verification → `process_mailersend_webhook_event`;
- a manual one-off route using `reauthorize_one_off_test_delivery` and the same Edge Function.

This is historical read-only evidence captured in the repository audit, not a fresh read of the currently active n8n instance. The connected n8n service was not queried in this source-only pass. A current workflow export/version remains a required release gate.

## Confirmed candidate gaps to resolve

### Exact connection delivery authorization (PR42)
Migration `20261204150000_authorize_delivery_on_exact_shopify_connection.sql` checks many request, intervention, sequence, opportunity, customer and checkout connection relationships. However, sender identity resolution still selects from `henvalt.sending_identities` by tenant and channel, ordered by creation time, without a connection predicate. Provider config is then selected through that tenant-wide identity. It also returns the legacy tenant-level sender footer and name. This leaves a cross-store sender-routing gap.

### Connection-scoped sender profiles (PR45)
Migration `20261204180000_connection_scoped_sender_profiles.sql` introduces `shopify_sender_profiles` and a connection-scoped renderer. The renderer returns early when the HTML contains `data-henvalt-sender-footer="v1"`, before validating the active connection or profile. A caller-controlled marker therefore cannot be treated as authorization evidence. The migration also replaces the old tenant-level renderer with a no-op, while PR42's authorization path still calls that legacy renderer; the new profile renderer is not fully integrated into that path.

### Per-connection Shopify webhook capability (PR52)
Migration `20261205120000_per_connection_shopify_webhook_capability.sql` scopes ingress capabilities by connection and topic. It also maintains a payload fingerprint keyed by connection, topic and payload hash. The corresponding acceptance test explicitly treats an identical body with a changed delivery ID as a duplicate. This suppresses distinct Shopify deliveries that happen to have identical bytes. Delivery identity must instead be based on Shopify's per-delivery `X-Shopify-Webhook-Id`; payload hash should be a conflict check for reuse of that same delivery ID, not a cross-delivery deduplication key. Important nuance: Shopify's body HMAC authenticates the raw body, not these headers. The per-connection/topic ingress capability and trusted Worker boundary remain separate controls; do not describe the delivery-ID header itself as HMAC-authenticated. `X-Shopify-Event-Id` is correlation metadata, not a delivery deduplication key.


## Read-only Supabase environment snapshot — 2026-12-05

The connected Supabase catalogs were inspected read-only. No SQL writes, migrations, function changes, or data reads were performed.

### Production project

- Migration history: 178 recorded migrations; latest recorded version is `20261114174204` (`fix_mailersend_token_browse_case_expression`).
- `henvalt.delivery_requests` does not have `generation_number`, `provider_egress_started_at`, or `shopify_connection_id`.
- `henvalt.recovery_interventions` does not have `shopify_connection_id`.
- `henvalt.delivery_attempts` does not have `shopify_connection_id`.
- `henvalt.sending_identities` and `henvalt.provider_configs` have no Shopify connection column.
- `henvalt.shopify_sender_profiles` is absent.

### Staging project

- Migration history: 63 recorded migrations; latest recorded version is `20261129045513` (`delivery_retry_credential_lease`).
- `henvalt.delivery_requests` has `generation_number`, `provider_egress_started_at`, and nullable `shopify_connection_id`.
- `henvalt.recovery_interventions` and `henvalt.delivery_attempts` have nullable `shopify_connection_id`.
- `henvalt.sending_identities` and `henvalt.provider_configs` still have no Shopify connection column.
- `henvalt.shopify_sender_profiles` is absent.
- The repository tree at the inspected integration baseline does not contain a migration file matching the staging history entry `20261129045513_delivery_retry_credential_lease`. This is a migration-source reproducibility gap to reconcile.

### Consequence

Production and staging are not a simple promotion pair. Their recorded migration histories and live catalog shapes differ materially. The staging history is also not fully reproducible from the checked-in migration directory. Do not apply the candidate PR42/45/52/53 migrations directly to production. First establish a source-controlled production baseline, reconcile the missing staging migration, and produce a reviewed schema diff with explicit backfill/quarantine rules.

### Additional sender-path verification

The checked staging definition of `henvalt.assert_mailersend_delivery_envelope` selects active `sending_identities` by tenant, channel, delivery mode and active status, then joins `provider_configs` by tenant. It does not constrain the sender identity to the request's Shopify connection. PR42's candidate authorization migration independently retains the same tenant-wide identity selection. Therefore fixing only `authorize_delivery_request` is insufficient: the envelope-verification RPC must resolve the same exact connection-scoped route, or it can reintroduce cross-store sender selection after authorization.

## Next implementation sequence

1. Finish the source map for the exact active delivery workflow and all callers of authorization, token claim, egress fencing, result recording, and provider webhook settlement.
2. Reconcile PR40's server-owned envelope with the existing generation-aware handler; do not introduce a second authorization owner.
3. Integrate connection-scoped sender identity and profile selection into the exact delivery authorization/envelope path. Remove marker trust and verify INSERT/UPDATE behavior.
4. Correct webhook receipt identity to per-connection delivery ID while preserving the per-connection/topic capability. Keep business-effect idempotency separate.
5. Run source tests, then the existing PostgreSQL 17 acceptance/concurrency suites against a faithful schema fixture. A synthetic fixture must be labeled as such.
6. Independently review all resulting diffs and CI evidence before any merge or deployment.

## Explicit non-claims

This source review does not establish the current production schema, current deployed Edge Function bytes, current n8n active version, current Cloudflare Worker version, or whether any candidate migration has been deployed. Those require fresh read-only checks against the connected services. No production action is authorized by this document.
