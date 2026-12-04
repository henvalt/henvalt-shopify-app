# Production provider-send interlock — release gate

## Purpose

The production MailerSend delivery path releases its tenant credential through `henvalt.get_mailersend_token_for_delivery(uuid, uuid)`. This migration adds a database-enforced, default-deny interlock for new provider credential releases and new send claims.

This is **not an emergency stop** and must not be described as one.

## Default behavior

- The interlock is created with `provider_sending_enabled = false`.
- A missing control row also means disabled.
- A trigger blocks delivery requests from entering the provider-claim state while disabled.
- The credential-release RPC checks the interlock before invoking the legacy token reader.
- A missing, null, cross-tenant or otherwise unverifiable `message_reference` is rejected before credential release.
- The legacy manual `test_only` message path remains blocked even when ordinary sending is explicitly enabled.
- Operator changes are recorded in an append-only audit table.
- Application roles, including `service_role`, cannot directly change the control row or invoke the operator setter.

## Exact safety boundary

The interlock blocks new send claims and credential releases while closed. It cannot recall a credential already returned to an Edge Function, cancel a provider HTTP request already in progress, pause n8n, or prove that every possible credential reader is covered.

The production Edge Function still accepts caller-supplied recipient and message fields. The live n8n workflow could not be verified. **Do not enable provider sending** until immutable stored-envelope authorization, every credential-release path, n8n execution state, suppression/unsubscribe checks and no-send staging acceptance are verified.

## Read-only production credential-reader inventory

A catalog scan of production functions referencing `vault.decrypted_secrets` identified these MailerSend-related paths:

- `henvalt.get_mailersend_token_for_delivery(uuid,uuid)`: provider API token release used by the delivery function; this migration wraps it.
- `henvalt.get_mailersend_global_secret_for_validation()`: separate global MailerSend secret reader. A read-only scan of all 17 currently active production Edge Functions found no caller. The candidate migration revokes `service_role` and app-role execution so the raw global credential cannot be fetched through this RPC. This does not prove there are no external/manual callers; verify those before production migration.
- `henvalt.get_mailersend_reply_to_for_delivery(uuid,uuid)`: reads reply-routing secrets to construct a reply address; it does not return the MailerSend API credential, but its side effects and invocation should be reviewed as part of delivery authorization.

Other readers in the catalog concern Shopify, Groq, HMAC/webhook verification or Vault administration and are not established as MailerSend provider-send credential paths. This inventory is based on function source text and is not proof that no dynamic SQL or external secret path exists.

## Operational incident procedure

If a mis-send or suspected provider credential compromise occurs:

1. Close the database new-send interlock.
2. Pause/disable the active HENVALT n8n delivery workflow and any alternate schedulers.
3. Identify and drain/observe in-flight requests; the SQL gate cannot cancel them.
4. Rotate/revoke the MailerSend API credential through the provider control panel, then update the stored secret only after the incident is contained.
5. Verify no further provider requests are accepted, review delivery logs and audit events, and keep the gate closed pending approval.

This is an operator procedure, not an automated or independently verified kill switch. The current n8n workflow state is unverified.

## Deployment prerequisites checked against production schema

- `henvalt.get_mailersend_token_for_delivery(uuid, uuid)` exists.
- `henvalt.delivery_requests` contains `message_reference`, `provider_claimed_at` and a `delivery_state` status type with `UNKNOWN`.
- `henvalt.messages.metadata` exists.
- `henvalt.provider_send_control` and the renamed legacy wrapper do not already exist.

These checks were read-only. The isolated PostgreSQL fixture validates the SQL contract but is not a production schema clone.

## Release policy

Keep this PR draft. Do not merge, deploy, or enable sending without founder approval and separate validation of the stored delivery envelope, all credential readers, current n8n graph, provider limits, unsubscribe/suppression handling and end-to-end no-send staging evidence.
