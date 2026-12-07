import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const migration = readFileSync(
  new URL('../supabase/migrations/20261207140000_production_mailersend_token_egress_lock.sql', import.meta.url),
  'utf8',
);

test('production-lineage candidate targets the legacy MailerSend token RPC', () => {
  assert.ok(migration.includes("to_regprocedure('henvalt.get_mailersend_token_for_delivery_legacy_v1(uuid,uuid)')"));
  assert.ok(migration.includes("to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)')"));
  assert.ok(migration.includes('COALESCE('));
  assert.ok(migration.includes('MAILERSEND_LEGACY_TOKEN_AUTHORIZER_MISSING'));
  assert.ok(!migration.includes("to_regprocedure('henvalt.mark_mailersend_provider_egress_started"));
});

test('recipient serialization and customer row lock precede delivery claim', () => {
  const block = migration.slice(migration.indexOf("v_oid := COALESCE("));
  const injected = block.slice(block.indexOf('$anchor$'));
  const customerLock = injected.indexOf('PERFORM henvalt.lock_customer_communication_customer');
  const lock = injected.indexOf('PERFORM henvalt.lock_customer_communication_identity');
  const customerShare = injected.indexOf('FOR SHARE OF c');
  const claim = injected.indexOf('UPDATE henvalt.delivery_requests dr');
  assert.ok(customerLock >= 0 && lock > customerLock && customerShare > lock && claim > customerShare);
  assert.ok(injected.includes('lower(btrim(dr.recipient_reference)) = v_recipient_email'));
  assert.ok(injected.includes('dr.opportunity_id = v_opportunity_id'));
});

test('consent, suppression, and privacy writers share the same identity lock', () => {
  for (const signature of [
    'apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)',
    'upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)',
    'redact_shopify_customer_data(uuid,text,text)',
    'process_mailersend_inbound_reply(jsonb,text)',
    'process_mailersend_webhook_event(jsonb,text)',
    'unsubscribe_customer_by_token(text)',
  ]) {
    assert.ok(migration.includes(`henvalt.${signature}`), `missing writer patch: ${signature}`);
  }
  assert.ok(migration.includes('lock_customer_communication_customer('));
  assert.ok(migration.includes('lock_customer_communication_customer_set'));
  assert.ok(migration.includes('lock_customer_communication_identity_set'));
  assert.ok(migration.includes('lock_customer_communication_identity_pair'));
});

test('candidate explicitly does not claim to hold a database lock across external HTTP send', () => {
  assert.ok(migration.includes('token-returning RPC'));
  assert.ok(migration.includes('Candidate only'));
});

const v2Migration = readFileSync(
  new URL('../supabase/migrations/20261205180000_mailersend_delivery_claim_leases.sql', import.meta.url),
  'utf8',
);
const v2EgressLockMigration = readFileSync(
  new URL('../supabase/migrations/20261207150000_v2_mailersend_final_egress_identity_lock.sql', import.meta.url),
  'utf8',
);

test('v2 final egress takes the shared recipient lock before parent and request row locks', () => {
  assert.ok(v2EgressLockMigration.includes("to_regprocedure(\n    'henvalt.begin_mailersend_delivery_egress_v2("));
  assert.ok(v2EgressLockMigration.includes('uuid,uuid,uuid,text,bigint,uuid,text,integer'));
  assert.ok(v2EgressLockMigration.includes('V2_FINAL_EGRESS_RPC_MISSING'));
  assert.ok(v2EgressLockMigration.includes('lock_customer_communication_customer'));
  assert.ok(v2EgressLockMigration.includes('lock_customer_communication_identity'));
  assert.ok(v2EgressLockMigration.includes('dr.recipient_reference'));
  assert.ok(v2EgressLockMigration.includes('customer email is still the current'));
  assert.ok(v2EgressLockMigration.includes('v_anchor'));
  const start = v2Migration.indexOf('CREATE OR REPLACE FUNCTION henvalt.begin_mailersend_delivery_egress_v2');
  const end = v2Migration.indexOf('CREATE OR REPLACE FUNCTION henvalt.record_mailersend_delivery_result_v2', start);
  const fn = v2Migration.slice(start, end);
  assert.ok(fn.indexOf('SELECT dr.intervention_id') < fn.indexOf('FOR UPDATE'));
  assert.ok(fn.includes('mark_mailersend_provider_egress_started'));
});

test('v2 final-egress lock is documented as transaction-scoped, not held over HTTP', () => {
  assert.ok(v2EgressLockMigration.includes('released when this RPC commits'));
  assert.ok(v2EgressLockMigration.includes('does not hold a lock across MailerSend network I/O'));
});
