# Staging delivery retry worker

## Scope

This worker processes only `execute_delivery_retry_generation` jobs for the
isolated staging Supabase project. It is separate from the generation-one
dispatcher and does not create its own schedule.

## Processing order

1. Authenticate the service-role caller and verify the staging URL is pinned.
2. Read the global provider-send control. If disabled or unavailable, return
   without claiming a job.
3. Claim exactly one retry job type using `claim_next_job`.
4. Validate tenant, intervention, request and generation (2 or 3).
5. Load the immutable retry envelope through
   `load_delivery_retry_envelope`.
6. Resolve the current tenant sender identity and delivery context.
7. Authorize with `authorize_delivery_request_with_retry_lease`.
8. Call the protected MailerSend function with the exact retry job identity.
   That function renews the lease before releasing the Vault credential and
   uses the retry-specific final provider-egress fence.
9. Record ACCEPTED, FAILED, REJECTED or UNKNOWN durably before completing the
   background job.

## Failure semantics

- Provider-send OFF: no job is claimed.
- Invalid job payload: dead-lettered; no provider call.
- Lost lease / denied authorization: dead-lettered; no provider call.
- Transient sender/configuration lookup failures before provider dispatch:
  retry the job with bounded delay.
- Ambiguous provider transport or unclassified response after authorization:
  record UNKNOWN and complete the job; never automatically replay.
- If a provider response is received but result recording fails, the job is
  dead-lettered for manual reconciliation rather than sent again.
- Retry worker never enables provider sending and never changes billing.

## Deployment gates

- Candidate PR only; do not deploy until the credential overload migration is
  reviewed and applied to isolated staging.
- Keep the provider-send interlock OFF during initial deployment and paused
  behavior verification.
- Do not add a cron schedule until the manual end-to-end retry acceptance
  suite passes.
- No production deployment, email, billing, or schedule is part of this PR.
