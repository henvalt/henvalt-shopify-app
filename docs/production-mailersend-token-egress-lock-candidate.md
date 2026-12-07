# Production MailerSend token-boundary candidate

This candidate targets the production lineage's legacy
`henvalt.get_mailersend_token_for_delivery(uuid,uuid)` RPC. It does not target
the integrated-staging-only `mark_mailersend_provider_egress_started` function.

## What it protects

- Consent, customer-email changes, inbound opt-outs, provider suppression events,
  public unsubscribe, and Shopify privacy erasure serialize on the same
  tenant-scoped normalized-recipient transaction advisory lock.
- The token-returning RPC takes that lock before it claims a delivery request,
  locks the matching customer row `FOR SHARE`, and performs its existing
  eligibility/suppression checks before returning a provider token.
- The patch is fail-closed if any required production function or exact rewrite
  anchor is missing. It is a candidate migration only.

## Critical limitation

The lock is released when the database RPC transaction ends. The MailerSend HTTP
request happens later in the n8n workflow. Therefore this candidate closes the
race where revocation/suppression/privacy erasure commits **before token
authorization**, but it cannot prove that a revocation occurring **after token
return and before the HTTP request** prevents that request.

Do not describe this as a complete final-network-egress fence. To close that
remaining interval, the actual active n8n delivery graph must be inspected and
the sender must be moved behind a single controlled egress service/proxy that
performs the final eligibility check and owns the provider request. The live n8n
workflow read failed during this work, so the active caller graph is unverified.

## Safety boundary

- No production or staging database write.
- No n8n workflow edit or execution.
- No provider request or email.
- No merge, deploy, activation, or release.
