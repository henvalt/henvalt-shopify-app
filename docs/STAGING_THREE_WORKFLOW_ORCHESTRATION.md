# HENVALT three-workflow orchestration

This candidate coordinator keeps the product architecture at exactly three
logical workflows:

1. **HENVALT_INGEST** — Shopify webhooks enter through the existing ingress.
2. **HENVALT_RECOVERY** — candidate scan, then one recovery executor job.
3. **HENVALT_DELIVERY** — generation-one dispatcher and retry-generation
   worker, each processing its own queue.

The coordinator is a staging-only Edge Function. It does not add a fourth
workflow or create a schedule. It invokes the existing worker Edge Functions
using the staging service-role credential and passes only fixed payloads.

## Invocation modes

- `POST { "mode": "RECOVERY" }`: run candidate scan first; if it succeeds,
  invoke one recovery executor pass.
- `POST { "mode": "DELIVERY" }`: invoke the generation-one dispatcher and
  retry worker. Both are attempted because their queues are independent.

Only a small safe summary is returned. Worker payloads, customer information,
message contents, delivery IDs and provider details are not forwarded.

## Safety

- Hard-pinned to the isolated staging Supabase URL.
- Requires the service-role bearer.
- Downstream workers retain their own authentication, staging pinning,
  eligibility checks and provider-send interlock.
- Delivery workers independently check global provider-send control before
  claiming a queue item. A paused worker does not claim or send.
- No cron configuration is included.
- No production migration, deployment, email or billing operation is included.

## Scheduling is deliberately deferred

After manual staging acceptance, the intended schedule is one recovery tick
(e.g. every five minutes) and one delivery tick (e.g. every minute), plus
event-driven Shopify ingest. Do not create these cron jobs until the real
Shopify OAuth/webhook, recovery, tracking/unsubscribe, delivery pause and
attribution/billing acceptance checks have passed.
