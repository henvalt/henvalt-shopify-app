import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const migration = readFileSync(
  new URL('../supabase/migrations/20261207140000_production_mailersend_token_egress_lock.sql', import.meta.url),
  'utf8',
);

test('production-lineage candidate targets the legacy MailerSend token RPC', () => {
  assert.ok(migration.includes("to_regprocedure('henvalt.get_mailersend_token_for_delivery(uuid,uuid)')"));
  assert.ok(migration.includes('PRODUCTION_MAILERSEND_TOKEN_RPC_MISSING'));
  assert.ok(!migration.includes("to_regprocedure('henvalt.mark_mailersend_provider_egress_started"));
});

test('recipient serialization and customer row lock precede delivery claim', () => {
  const block = migration.slice(migration.indexOf("v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery"));
  const injected = block.slice(block.indexOf('$anchor$'));
  const lock = injected.indexOf('PERFORM henvalt.lock_customer_communication_identity');
  const customerShare = injected.indexOf('FOR SHARE OF c');
  const claim = injected.indexOf('UPDATE henvalt.delivery_requests dr');
  assert.ok(lock >= 0 && customerShare > lock && claim > customerShare);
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
  assert.ok(migration.includes('lock_customer_communication_identity_set'));
  assert.ok(migration.includes('lock_customer_communication_identity_pair'));
});

test('candidate explicitly does not claim to hold a database lock across external HTTP send', () => {
  assert.ok(migration.includes('token-returning RPC'));
  assert.ok(migration.includes('Candidate only'));
});
