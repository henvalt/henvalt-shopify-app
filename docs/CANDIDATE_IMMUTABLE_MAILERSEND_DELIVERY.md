# Candidate immutable MailerSend delivery envelope

This is a candidate replacement for the deployed `henvalt-mailersend-delivery` Edge Function. It is not deployed by this PR.

## Current production behavior

The deployed function accepts caller-supplied `to`, `from_email`, `from_name`, `subject`, `html_body`, `text_body`, and `reply_to`. It validates their basic syntax, then releases the MailerSend credential for the referenced delivery request and sends those caller-supplied fields. A service-role bearer is required, but the message envelope is not bound to the stored authorized message.

## Candidate behavior

- Caller supplies only tenant ID and delivery-request ID.
- Function fetches the delivery request's authoritative identity fields from the database.
- Calls `authorize_delivery_request`, which validates the request, customer/consent, stored message, unsubscribe link, sender identity, provider and current recovery state.
- Requires `can_send=true`.
- Takes recipient, sender, sender name, reply-to, subject and rendered content exclusively from the authorization RPC response.
- Releases the MailerSend credential only after authorization.
- Requires `mark_mailersend_provider_egress_started` to return true immediately before provider HTTP egress; missing or rejected fence means no send.
- Ignores any caller-supplied content or envelope overrides.

## Acceptance required

- PostgreSQL 17 clone of the complete production schema plus candidate migrations.
- Deno type-check and unit tests.
- Verify mismatched tenant/request, message/intervention, recipient, idempotency key, disabled consent, suppression, missing unsubscribe URL, inactive sender, and wrong provider all fail before credential release.
- Verify caller-supplied envelope override fields have no effect.
- Verify duplicate/retry and ambiguous provider transport semantics do not double-send.
- Verify n8n passes only IDs and cannot bypass authorization.
- Verify the new-send interlock is active in the same database release before enabling provider egress.

No production function, SQL, credential, provider call, or email is changed by this candidate.
