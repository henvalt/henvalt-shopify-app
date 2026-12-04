import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const migration = readFileSync(
  new URL('../supabase/migrations/20261204120000_connection_scoped_attribution_and_privacy_export_guard.sql', import.meta.url),
  'utf8'
);

test('order attributions and privacy requests gain explicit nullable connection identity without guessed backfill', () => {
  assert.match(migration, /alter table henvalt\.order_attributions\s+add column if not exists shopify_connection_id uuid/i);
  assert.match(migration, /alter table henvalt\.shopify_privacy_requests\s+add column if not exists shopify_connection_id uuid/i);
  assert.match(migration, /references henvalt\.shopify_connections\(id\)\s+on delete restrict/i);
  assert.match(migration, /references henvalt\.shopify_connections\(id\)\s+on delete set null/i);
  assert.doesNotMatch(migration, /update henvalt\.order_attributions\s+set shopify_connection_id\s*=/i);
  assert.doesNotMatch(migration, /update henvalt\.shopify_privacy_requests\s+set shopify_connection_id\s*=/i);
});

test('an attribution inherits its connection only from the exact parent order', () => {
  assert.match(migration, /create or replace function henvalt\.capture_order_attribution_connection_scope/);
  assert.match(migration, /from henvalt\.orders o\s+where o\.id = new\.order_id/i);
  assert.match(migration, /v_order_tenant_id is distinct from new\.tenant_id/);
  assert.match(migration, /new\.shopify_connection_id := v_order_connection_id/);
  assert.match(migration, /ORDER_ATTRIBUTION_CONNECTION_ORDER_MISMATCH/);
  assert.match(migration, /ORDER_ATTRIBUTION_CONNECTION_IDENTITY_IMMUTABLE/);
});

test('all three attribution match paths require the order connection', () => {
  const evaluator = migration.split('create or replace function henvalt.evaluate_order_attribution')[1]
    .split('revoke all on function henvalt.evaluate_order_attribution')[0];
  assert.match(evaluator, /select tenant_id, shopify_connection_id, customer_id, checkout_id/);
  assert.match(evaluator, /if v_connection_id is not null and/);
  assert.ok((evaluator.match(/shopify_connection_id = v_connection_id/g) || []).length >= 6);
  assert.match(evaluator, /unscoped_order_no_billable_attribution/);
  assert.match(evaluator, /'connection_scope_enforced',true/);
  assert.match(evaluator, /insert into henvalt\.order_attributions\s*\(\s*tenant_id, shopify_connection_id, order_id/i);
});

test('privacy receipt persistence resolves signed shop domain, shop ID and tenant to one active connection', () => {
  const persist = migration.split('create or replace function henvalt.persist_shopify_privacy_request')[1]
    .split('revoke all on function henvalt.persist_shopify_privacy_request')[0];
  assert.match(persist, /lower\(sc\.shop_domain\) = lower\(p_shop_domain\)/);
  assert.match(persist, /sc\.shopify_shop_id = p_shopify_shop_id/);
  assert.match(persist, /sc\.tenant_id = p_tenant_id/);
  assert.match(persist, /sc\.active = true/);
  assert.match(persist, /v_effective_status := 'REVIEW_REQUIRED'/);
  assert.match(persist, /tenant_id, shopify_connection_id, shop_domain, shopify_shop_id/);
});

test('customer-data export is fail-closed until the full data model is connection-scoped', () => {
  const exportLease = migration.split('create or replace function henvalt.export_shopify_customer_data_with_lease')[1]
    .split('revoke all on function henvalt.export_shopify_customer_data_with_lease')[0];
  assert.doesNotMatch(exportLease, /henvalt\.export_shopify_customer_data\s*\(/);
  assert.match(exportLease, /result_payload = null/);
  assert.match(exportLease, /'review_required', true/);
  assert.match(exportLease, /connection_scoped_customer_export_not_implemented/);
  assert.match(migration, /connection_scoped_customer_export_not_implemented/);
});

test('legacy tenant-wide export and deletion RPCs cannot execute their unsafe behavior', () => {
  assert.match(migration, /CONNECTION_SCOPED_PRIVACY_EXPORT_NOT_IMPLEMENTED/);
  assert.match(migration, /CONNECTION_SCOPED_CUSTOMER_REDACTION_NOT_IMPLEMENTED/);
  assert.match(migration, /CONNECTION_SCOPED_SHOP_REDACTION_NOT_IMPLEMENTED/);
  assert.match(migration, /revoke all on function henvalt\.export_shopify_customer_data\(uuid,text,text\)[\s\S]*?service_role/);
  assert.match(migration, /revoke all on function henvalt\.redact_shopify_customer_data\(uuid,text,text\)[\s\S]*?service_role/);
  assert.match(migration, /revoke all on function henvalt\.redact_shopify_shop_data\(uuid\)[\s\S]*?service_role/);
});

test('privacy queue records the specific fail-closed export reason', () => {
  const queue = migration.split('create or replace function henvalt.process_shopify_privacy_queue')[1]
    .split('revoke all on function henvalt.process_shopify_privacy_queue')[0];
  assert.match(queue, /coalesce\(nullif\(v_result->>'reason',''\), 'customer_record_not_found'\)/);
  assert.match(queue, /REVIEW_REQUIRED/);
  assert.match(queue, /redact_shopify_customer_data_checked_with_lease/);
  assert.match(queue, /redact_shopify_shop_data_with_lease/);
});
