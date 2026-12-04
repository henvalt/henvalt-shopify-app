import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const migration = readFileSync(
  new URL('../supabase/migrations/20261204130000_confirmed_connection_only_billing.sql', import.meta.url),
  'utf8'
);

test('only confirmed connection-scoped attribution can carry billable value', () => {
  assert.match(migration, /attribution_confidence\s*=\s*'CONFIRMED'/i);
  assert.match(migration, /shopify_connection_id\s+is\s+not\s+null/i);
  assert.match(migration, /order_attributions_billable_requires_confirmed_connection/);
  assert.match(migration, /attribution_confidence\s+is\s+distinct\s+from\s+'CONFIRMED'/i);
});

test('historical unscoped and non-confirmed billable rows are zeroed, never guessed', () => {
  assert.match(migration, /update henvalt\.order_attributions[\s\S]*?set attributed_value = 0/i);
  assert.match(migration, /historical_unscoped_attribution/);
  assert.match(migration, /non_confirmed_attribution/);
});

test('both leased privacy redaction wrappers are explicitly fail-closed', () => {
  const customer = migration.split('create or replace function henvalt.redact_shopify_customer_data_checked_with_lease')[1]
    .split('revoke all on function henvalt.redact_shopify_customer_data_checked_with_lease')[0];
  const shop = migration.split('create or replace function henvalt.redact_shopify_shop_data_with_lease')[1]
    .split('revoke all on function henvalt.redact_shopify_shop_data_with_lease')[0];
  assert.match(customer, /lease_token is distinct from p_lease_token/i);
  assert.match(customer, /shopify_connection_id is null/i);
  assert.match(customer, /connection_scoped_customer_redaction_not_implemented/);
  assert.doesNotMatch(customer, /delete\s+from/i);
  assert.match(shop, /lease_token is distinct from p_lease_token/i);
  assert.match(shop, /shopify_connection_id is null/i);
  assert.match(shop, /connection_scoped_shop_redaction_not_implemented/);
  assert.doesNotMatch(shop, /delete\s+from/i);
});
