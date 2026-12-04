# Production provider-send interlock — release gate

## Purpose

The production MailerSend delivery path currently releases a provider credential through `henvalt.get_mailersend_token_for_delivery(uuid, uuid)`. This migration wraps that existing credential-release boundary with a database-enforced, default-deny global provider-send interlock.

## Default behavior

- The interlock is created with `provider_sending_enabled = false`.
- A missing control row also means disabled.
- A trigger blocks delivery requests from entering the provider-claim state while disabled.
- The credential-release RPC checks the interlock before invoking the legacy token reader, so a closed gate blocks before the Vault secret read.
- The legacy manual `test_only` message path remains blocked even when ordinary sending is explicitly enabled.
- Operator changes are recorded in an append-only audit table.
- Application roles, including `service_role`, cannot directly change the control row or invoke the operator setter.

## Important limitations

This migration is an emergency safety boundary, not full delivery-envelope authorization. The existing production Edge Function still accepts caller-supplied recipient and message fields. **Do not enable provider sending** until the stored delivery envelope is independently validated and the n8n caller path is verified.

The gate blocks new send claims and credential releases while closed. It cannot recall a credential already returned to an Edge Function or cancel a provider HTTP request that has already started. Closing the gate is therefore not a substitute for stopping the active n8n workflow and draining in-flight requests. The candidate egress-marker/envelope-binding path must be reviewed before the gate is ever opened.

## Deployment prerequisites checked against the current production schema

- `henvalt.get_mailersend_token_for_delivery(uuid, uuid)` exists.
- `henvalt.delivery_requests` contains `message_reference`, `provider_claimed_at` and a `delivery_state` status type with `UNKNOWN`.
- `henvalt.messages.metadata` exists.
- `henvalt.provider_send_control` and the renamed legacy wrapper do not already exist.

These checks were read-only. No production migration or Edge Function deployment was performed.

## Validation

The dedicated GitHub Actions workflow bootstraps disposable PostgreSQL 17, applies the migration, and verifies:
- default deny and missing-row fail-closed behavior;
- INSERT and UPDATE send-claim blocks;
- no Vault credential read while disabled;
- successful synthetic credential release only after explicit test enablement;
- the manual test-only route remains blocked;
- role grants and append-only audit behavior.

Passing this workflow validates the isolated SQL contract only. It does not authorize production deployment or prove the live n8n workflow is safe.

## Release policy

Keep the migration in a draft PR. Do not merge, deploy, or enable sending without founder approval and a separate review of the stored delivery envelope, current n8n graph, provider limits, unsubscribe/suppression handling and end-to-end no-send staging evidence.
