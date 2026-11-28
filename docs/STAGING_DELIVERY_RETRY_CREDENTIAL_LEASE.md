# Staging delivery retry credential-release contract

## Why this is required

The deployed staging schema currently exposes only the two-argument
`henvalt.get_mailersend_token_for_delivery(tenant_id, delivery_request_id)`
function. The protected MailerSend Edge Function already validates retry
identity and sends the five retry arguments for generations 2/3, but PostgREST
cannot resolve that overload until the migration in this change is applied.

Without this overload, retry delivery must fail closed before provider egress.

## Candidate migration

`202611280001_delivery_retry_credential_lease.sql` adds the five-argument
service-role-only overload. It:

1. Requires the service role and generation 2 or 3.
2. Renews and validates the exact retry job lease using
   `renew_delivery_retry_job_lease`.
3. Rechecks the global provider-send interlock.
4. Rejects one-off test-only messages.
5. Delegates the actual Vault-backed credential lookup and existing tenant,
   consent, suppression, sender-domain, eligibility and one-time claim checks
   to `get_mailersend_token_for_delivery_legacy_v1`.

The existing two-argument generation-one contract is unchanged.

## Safety and rollout

- Candidate migration only; not applied to staging or production by this PR.
- No provider sending enabled.
- No email, billing, scheduler or deployment changes.
- Apply only to the isolated staging database after review, then run the
  retry worker's database acceptance tests before enabling any retry execution.
- Production remains untouched.
