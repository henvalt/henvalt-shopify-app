# Candidate Shopify privacy webhook replacement

This source is a **candidate only**. It is not wired to Supabase deployment and must not be deployed before the required migrations have been applied and tested in isolated staging.

## Why this exists

The currently deployed `henvalt-shopify-privacy` Edge Function directly invokes the legacy tenant-wide functions `redact_shopify_customer_data` and `redact_shopify_shop_data`. Those routines can redact sibling stores in a multi-store tenant and can delete the whole tenant for shop-redact. The current production handler also resolves a tenant by shop domain without requiring the Shopify shop ID to match.

## Candidate behavior

- Verifies Shopify HMAC over the raw request body.
- Requires the Shopify shop domain, Shopify shop ID, topic, and webhook ID.
- Resolves only one active connection matching both domain and Shopify shop ID.
- Persists a server-computed SHA-256 receipt through `persist_shopify_privacy_request`, which independently checks the connection identity.
- Persists unmatched receipts without tenant scope for review.
- Never calls legacy tenant-wide export/redaction routines.
- Never marks an export or redaction complete in the webhook handler. The leased queue worker must return a durable completion or REVIEW_REQUIRED disposition.

## Required acceptance before deployment

1. Apply the connection-lineage and privacy-lease migrations to a disposable PostgreSQL 17 clone of the complete production schema.
2. Verify exact HMAC, shop-domain, and shop-ID mismatch behavior.
3. Verify duplicate webhook ID with changed body is rejected.
4. Verify customers/data_request never returns tenant-wide export data.
5. Verify customers/redact and shop/redact cannot invoke legacy routines.
6. Verify all three topics are durably queued, and unsupported scope ends in REVIEW_REQUIRED.
7. Verify webhook retries are idempotent and preserve the original receipt.
8. Verify Shopify's required response deadlines and manual review operations.

Do not deploy this source or apply candidate SQL to production as part of this PR.

## HMAC trust boundary

PostgreSQL does not recompute the Shopify HMAC. The Edge Function is the trusted verifier: it verifies the exact raw body using the Shopify app secret, then computes the SHA-256 receipt hash itself. The receipt RPC is restricted to `service_role` and validates the signed shop domain, signed body shop ID, active connection, and tenant mapping. The hash is an idempotency/integrity receipt, not a second HMAC proof. Do not grant this RPC to browser roles or accept a caller-provided hash from an untrusted client.
