# MailerSend reservation reconciliation runbook

Status: candidate operational contract only. This document does not authorize production changes, provider requests, emails, or direct reservation-table updates.

## Why this exists

The candidate strict delivery Edge Function commits the one-shot delivery claim, makes the MailerSend HTTP request while holding the session-level global, tenant, and recipient locks, and returns the provider response. It does not itself call `record_delivery_result` or update the reservation row.

The reservation is therefore settled by the downstream result path. The existing MailerSend provider-webhook function records `DELIVERED` for `activity.delivered` and `FAILED` for hard/soft bounce events, but this is not proof that every initial provider response or ambiguous transport outcome is settled. The active `HENVALT_DELIVERY` graph must be inspected to verify its result-recording node and error branches.

## Reservation states and safety policy

The candidate reservation table uses `RESERVED`, `CONSUMED`, and `RELEASED`.

- `RESERVED`: an email slot is held. It counts against the tenant's monthly limit.
- `CONSUMED`: the send was accepted, delivered, or has an ambiguous provider outcome. It counts against the limit.
- `RELEASED`: only a definitive non-send outcome may release the slot, and only when no earlier billable attempt exists for that delivery request.

The candidate `record_delivery_result` patch consumes a reservation for `ACCEPTED`, `DELIVERED`, or `UNKNOWN`. It releases on `FAILED` or `REJECTED` only when no prior email-usage measurement exists for the same request.

### Required result mapping

| Observed outcome | Required durable state | Retry policy |
| --- | --- | --- |
| MailerSend 2xx acceptance | `ACCEPTED` → `CONSUMED` | Do not resend the same request |
| Provider confirms delivered | `DELIVERED` → `CONSUMED` | Never resend |
| Provider confirms a definitive rejection | `REJECTED` → release only if no earlier billable attempt | Retry only through a newly authorized request after eligibility recheck |
| Provider response is ambiguous (including an uncertain 5xx) | `UNKNOWN` → `CONSUMED` | No automatic retry |
| Edge transport timeout / connection failure after claim | `UNKNOWN` → `CONSUMED` | No automatic retry |
| Edge process exits after claim and before a durable result | Keep `RESERVED` and count it | No automatic retry or age-based release |

A transport error returned as `provider_transport_ambiguous` with `henvalt_delivery_stage=provider_egress` must not be treated as a definitive rejection. The claim was already committed and the request may have reached MailerSend.

## Read-only investigation query

After the candidate migration is applied to a disposable staging database, this query reports old reservations alongside request, attempt, usage-measurement, and provider-event evidence. It is diagnostic only; it does not modify state.

```sql
SELECT
  r.tenant_id,
  r.delivery_request_id,
  r.reserved_at,
  r.updated_at AS reservation_updated_at,
  r.state AS reservation_state,
  dr.status AS delivery_status,
  dr.provider_claimed_at,
  dr.provider_message_id,
  a.attempt_count,
  a.attempt_states,
  a.latest_attempt_at,
  m.measurement_count,
  m.measured_units,
  p.provider_event_count,
  p.provider_event_types,
  p.latest_provider_event_at
FROM henvalt.mailersend_email_usage_reservations r
LEFT JOIN henvalt.delivery_requests dr
  ON dr.id = r.delivery_request_id
 AND dr.tenant_id = r.tenant_id
LEFT JOIN LATERAL (
  SELECT
    count(*)::integer AS attempt_count,
    array_agg(da.state::text ORDER BY da.attempt_number) AS attempt_states,
    max(da.attempted_at) AS latest_attempt_at
  FROM henvalt.delivery_attempts da
  WHERE da.tenant_id = r.tenant_id
    AND da.delivery_request_id = r.delivery_request_id
) a ON true
LEFT JOIN LATERAL (
  SELECT
    count(*)::integer AS measurement_count,
    coalesce(sum(eum.billable_units), 0) AS measured_units
  FROM henvalt.email_usage_measurements eum
  JOIN henvalt.delivery_attempts da
    ON da.id = eum.delivery_attempt_id
   AND da.tenant_id = eum.tenant_id
  WHERE da.tenant_id = r.tenant_id
    AND da.delivery_request_id = r.delivery_request_id
) m ON true
LEFT JOIN LATERAL (
  SELECT
    count(*)::integer AS provider_event_count,
    array_agg(pe.event_type ORDER BY pe.occurred_at) AS provider_event_types,
    max(pe.occurred_at) AS latest_provider_event_at
  FROM henvalt.provider_events pe
  WHERE pe.tenant_id = r.tenant_id
    AND pe.delivery_request_id = r.delivery_request_id
) p ON true
WHERE r.state = 'RESERVED'
  AND r.reserved_at < now() - interval '5 minutes'
ORDER BY r.reserved_at ASC;
```

## Reconciliation rules

1. Inspect the delivery request, attempts, provider events, and provider-side evidence together. A missing webhook is not proof that the provider did not accept the message.
2. If provider acceptance or delivery is established, the reservation must remain counted as consumed.
3. If transport outcome is ambiguous, retain the reservation as counted. Do not release it based only on age, a missing message ID, or a missing webhook.
4. Release only when there is authoritative evidence that the provider did not accept the request and no earlier billable attempt exists. The release must be performed by a future audited reconciliation RPC using the same tenant reservation lock; do not update the table directly.
5. If provider evidence cannot resolve the outcome, leave the reservation held and escalate for review. This sacrifices temporary capacity rather than risking duplicate customer emails or exceeding the merchant's cap.

## Launch blockers

- Retrieve the published active `HENVALT_DELIVERY` graph and verify that every provider response branch calls `record_delivery_result` exactly once with the correct state.
- Verify that the transport-ambiguous branch records `UNKNOWN` when possible and cannot enter an automatic retry path.
- Add an audited, idempotent reservation-reconciliation RPC/worker with the reservation lock and evidence-based release rules. It must never auto-release solely on age.
- Test accepted, definitive rejection, provider 5xx, network timeout, Edge termination after claim, delayed webhook, duplicate webhook, and missing webhook cases in no-send or mocked-provider staging.
- Confirm that the reconciliation process itself cannot create provider requests.

No production migration, deployment, workflow edit, workflow execution, provider request, email, or charge is part of this runbook.
