import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(
  new URL("../supabase/migrations/20261207120000_customer_communication_egress_lock.sql", import.meta.url),
  "utf8",
);

test("communication identity lock is tenant-scoped, normalized, and transaction-scoped", () => {
  assert.match(migration, /pg_advisory_xact_lock\s*\(\s*hashtextextended\s*\(/);
  assert.match(migration, /lower\(NULLIF\(btrim\(COALESCE\(p_email, ''\)\), ''\)\)/);
  assert.match(migration, /henvalt:customer-communication:/);
  assert.match(migration, /lock_customer_communication_identity_pair/);
  assert.match(migration, /CREATE OR REPLACE FUNCTION henvalt\.lock_customer_communication_identity_set/);
  assert.match(migration, /array_agg\(normalized\.email ORDER BY normalized\.email\)/);
  assert.match(migration, /ELSIF v_a < v_b THEN[\s\S]*?lock_customer_communication_identity\(p_tenant_id, v_a\)[\s\S]*?lock_customer_communication_identity\(p_tenant_id, v_b\)/);
  assert.match(migration, /ELSE[\s\S]*?lock_customer_communication_identity\(p_tenant_id, v_b\)[\s\S]*?lock_customer_communication_identity\(p_tenant_id, v_a\)/);
});

test("every confirmed customer consent or suppression writer is patched", () => {
  for (const signature of [
    "apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)",
    "upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)",
    "process_mailersend_inbound_reply(jsonb,text)",
    "process_mailersend_webhook_event(jsonb,text)",
    "unsubscribe_customer_by_token(text)",
    "redact_shopify_customer_data(uuid,text,text)",
  ]) {
    assert.ok(migration.includes(signature), "missing writer patch: " + signature);
  }
  assert.match(migration, /lock_customer_communication_identity_pair\([\s\S]*?p_email,[\s\S]*?SELECT c\.email[\s\S]*?shopify_customer_id/);
  assert.match(migration, /lock_customer_communication_identity\(v_tenant, v_sender\)/);
  assert.match(migration, /lock_customer_communication_identity\(v_tenant, v_email\)/);
  assert.match(migration, /FOR UPDATE OF ut, c;/);
  assert.match(migration, /FOR UPDATE OF ut;/);
  assert.match(migration, /lock_customer_communication_identity\(v_tenant_id, v_email\)/);
  assert.match(migration, /lock_customer_communication_identity_set\([\s\S]*?ARRAY\[v_email\][\s\S]*?array_agg\(c\.email\)/);
});

test("final egress takes the communication lock before lifecycle row locks", () => {
  const markerPatch = migration.slice(migration.indexOf("mark_mailersend_provider_egress_started(uuid,uuid)"));
  const executableReplacement = markerPatch.slice(markerPatch.indexOf("$replacement$"));
  const keyLock = executableReplacement.indexOf("lock_customer_communication_identity(p_tenant_id, v_recipient_email)");
  const customerLock = executableReplacement.indexOf("FOR SHARE OF c");
  const parentLock = executableReplacement.indexOf("SELECT * INTO v_intervention");
  assert.notEqual(keyLock, -1);
  assert.ok(customerLock > keyLock, "identity key must precede customer row lock");
  assert.ok(parentLock > customerLock, "customer row lock must precede lifecycle row lock");
});

test("final egress rechecks consent, recipient identity, suppression and eligibility", () => {
  assert.match(migration, /c\.email_consent IS TRUE/);
  assert.match(migration, /lower\(btrim\(c\.email\)\) = lower\(btrim\(v_request\.recipient_reference\)\)/);
  assert.match(migration, /FROM henvalt\.email_suppressions es[\s\S]*?es\.active IS TRUE/);
  assert.match(migration, /lower\(btrim\(es\.email_normalized\)\) = lower\(btrim\(v_request\.recipient_reference\)\)/);
  assert.match(migration, /evaluate_opportunity_communication_eligibility\([\s\S]*?->>'allowed'/);
  assert.match(migration, /DELIVERY_COMMUNICATION_NOT_ELIGIBLE/);
});
