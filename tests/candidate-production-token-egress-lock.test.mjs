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

test('global, tenant and recipient locks plus billing recheck precede delivery claim', () => {
  const block = migration.slice(migration.indexOf("v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery"));
  const injected = block.slice(block.indexOf('$anchor$'));
  const globalLock = injected.indexOf('henvalt:mailer-send-global-eligibility');
  const tenantLock = injected.indexOf('henvalt:mailer-send-tenant:');
  const lock = injected.indexOf('PERFORM henvalt.lock_customer_communication_identity');
  const customerShare = injected.indexOf('FOR SHARE OF c');
  const billingCheck = injected.indexOf('PERFORM henvalt.assert_mailersend_delivery_entitlement(p_tenant_id)');
  const claim = injected.indexOf('UPDATE henvalt.delivery_requests dr');
  assert.ok(globalLock >= 0 && tenantLock > globalLock && lock > tenantLock);
  assert.ok(customerShare > lock && billingCheck > customerShare && claim > billingCheck);
  assert.ok(injected.includes('pg_advisory_xact_lock_shared'));
  assert.ok(injected.includes('lower(btrim(dr.recipient_reference)) = v_recipient_email'));
  assert.ok(injected.includes('dr.opportunity_id = v_opportunity_id'));
});

test('final billing helper rechecks status, recovered-fee cap and monthly email limit', () => {
  assert.ok(migration.includes('CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_entitlement'));
  assert.ok(migration.includes("v_account.status = 'ACTIVE'"));
  assert.ok(migration.includes("v_account.status = 'PENDING' AND v_account.test_mode IS TRUE"));
  assert.ok(migration.includes('v_account.usage_cap_amount'));
  assert.ok(migration.includes('v_account.monthly_email_limit'));
  assert.ok(migration.includes('henvalt.billing_measurements'));
  assert.ok(migration.includes('henvalt.email_usage_measurements'));
  assert.ok(migration.includes("to_regprocedure('henvalt.measure_billing_entry(uuid,numeric)')"));
  assert.ok(migration.includes('MAILERSEND_BILLING_MEASUREMENT_TENANT_LOCK_PATCH_FAILED'));
});

test('consent, suppression, and privacy writers share the same identity lock', () => {
  for (const signature of [
    'apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)',
    'upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)',
    'redact_shopify_customer_data(uuid,text,text)',
    'process_mailersend_inbound_reply(jsonb,text)',
    'process_mailersend_webhook_event(jsonb,text)',
    'unsubscribe_customer_by_token(text)',
    'prepare_one_off_test_delivery(uuid,text)',
    'reauthorize_one_off_test_delivery(uuid,text)',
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
  assert.ok(v2EgressLockMigration.includes('lock_customer_communication_identity'));
  assert.ok(v2EgressLockMigration.includes('pg_advisory_xact_lock_shared'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-global-eligibility'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-tenant:'));
  assert.ok(v2EgressLockMigration.includes('dr.recipient_reference'));
  const globalLock = v2EgressLockMigration.indexOf('henvalt:mailer-send-global-eligibility');
  const tenantLock = v2EgressLockMigration.indexOf('henvalt:mailer-send-tenant:');
  const recipientLock = v2EgressLockMigration.indexOf('lock_customer_communication_identity');
  assert.ok(globalLock >= 0 && tenantLock > globalLock && recipientLock > tenantLock);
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

test('one-off preparation and retry reset serialize before opportunity/request row locks', () => {
  const prepareStart = migration.indexOf("to_regprocedure('henvalt.prepare_one_off_test_delivery(uuid,text)')");
  const prepareBlock = migration.slice(prepareStart);
  const prepareLock = prepareBlock.indexOf('lock_customer_communication_identity(v_tenant_id, v_allowed_recipient)');
  const prepareCheck = prepareBlock.indexOf('IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id');
  assert.ok(prepareStart >= 0 && prepareLock >= 0 && prepareCheck > prepareLock);

  const retryStart = migration.indexOf("to_regprocedure('henvalt.reauthorize_one_off_test_delivery(uuid,text)')");
  const retryBlock = migration.slice(retryStart);
  const retryLock = retryBlock.indexOf('lock_customer_communication_identity(v_tenant_id, v_allowed_recipient)');
  const retryCheck = retryBlock.indexOf('IF lower(btrim(COALESCE(p_recipient');
  assert.ok(retryStart >= 0 && retryLock >= 0 && retryCheck > retryLock);
});

test('all identified order, suppression, eligibility and tenant control writers join the shared egress lock', () => {
  for (const signature of [
    "to_regprocedure('henvalt.suppress_customer_recovery(uuid,uuid,text)')",
    "to_regprocedure('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)')",
    "to_regprocedure('henvalt.project_order_from_event(uuid)')",
    "to_regprocedure('henvalt.stop_recovery_after_order(uuid)')",
    "to_regprocedure('henvalt.reconcile_deferred_payment_webhooks(integer)')",
    "to_regprocedure('henvalt.deactivate_shopify_connection_on_uninstall(uuid,text,uuid,uuid)')",
    "to_regprocedure('henvalt.control_plane_update_app_preferences(text,text,jsonb)')",
    "to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)')",
    "to_regprocedure('henvalt.configure_mailersend_provider(uuid,text,text,text,text,text)')",
    "to_regprocedure('henvalt.configure_mailersend_global_provider(uuid,text,text,text,text)')",
    "to_regprocedure('henvalt.control_plane_set_billing_status(text,text,text)')",
    "to_regprocedure('henvalt.control_plane_disconnect_shop(text,uuid,uuid)')",
    "to_regprocedure('henvalt.control_plane_sync_billing_account(text,jsonb)')",
    "to_regprocedure('henvalt.control_plane_store_shopify_identity_suggestion(text,jsonb)')",
    "to_regprocedure('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)')",
    "to_regprocedure('henvalt.redact_shopify_shop_data(uuid)')",
    "to_regprocedure('henvalt.recover_stale_interventions(integer)')",
    "to_regprocedure('henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)')",
    "to_regprocedure('henvalt.bind_session_alias(uuid,text,text)')",
    "to_regprocedure('henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamp with time zone,numeric,character,jsonb,jsonb,text,uuid)')",
    "to_regprocedure('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)')",
  ]) assert.ok(migration.includes(signature), signature);
  assert.ok(migration.includes("henvalt:mailer-send-tenant:"));
  assert.ok(migration.includes("lock_tenant_mailersend_egress"));
});


test('order projection acquires tenant eligibility lock before recipient locks', () => {
  const start = migration.indexOf("to_regprocedure('henvalt.project_order_from_event(uuid)')");
  const end = migration.indexOf('-- Paid/confirmed order attribution', start);
  const block = migration.slice(start, end);
  const tenantLock = block.indexOf('lock_tenant_mailersend_egress(v_tenant_id)');
  const recipientLock = block.indexOf('lock_customer_communication_identity_pair(v_tenant_id, v_email, v_existing_email)');
  assert.ok(start >= 0 && tenantLock >= 0 && recipientLock > tenantLock,
    'order projection must follow sender lock order: tenant before recipient');
});

test('billing and alias direct DML is revoked while email-usage and global writers are locked', () => {
  assert.ok(migration.includes('REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'));
  assert.ok(migration.includes('henvalt.billing_accounts'));
  assert.ok(migration.includes('henvalt.session_aliases'));
  assert.ok(migration.includes('guard_tenant_mailersend_egress'));
  assert.ok(migration.includes('email_usage_measurements_mailersend_egress_lock'));
  assert.ok(migration.includes('guard_communication_jurisdiction_policy_egress'));
  assert.ok(migration.includes('communication_jurisdiction_policy_egress_lock'));
  assert.ok(migration.includes('country_code_registry_mailersend_egress_lock'));
  assert.ok(migration.includes('henvalt:mailer-send-global-eligibility'));
  assert.equal(migration.includes('billing_accounts_mailersend_egress_lock'), false);
  assert.equal(migration.includes('session_aliases_mailersend_egress_lock'), false);
});
));
  const globalLock = injected.indexOf('henvalt:mailer-send-global-eligibility');
  const tenantLock = injected.indexOf('henvalt:mailer-send-tenant:');
  const lock = injected.indexOf('PERFORM henvalt.lock_customer_communication_identity');
  const customerShare = injected.indexOf('FOR SHARE OF c');
  const billingCheck = injected.indexOf('PERFORM henvalt.assert_mailersend_delivery_entitlement(p_tenant_id)');
  const claim = injected.indexOf('UPDATE henvalt.delivery_requests dr');
  assert.ok(globalLock >= 0 && tenantLock > globalLock && lock > tenantLock);
  assert.ok(customerShare > lock && billingCheck > customerShare && claim > billingCheck);
  assert.ok(injected.includes('pg_advisory_xact_lock_shared'));
  assert.ok(injected.includes('lower(btrim(dr.recipient_reference)) = v_recipient_email'));
  assert.ok(injected.includes('dr.opportunity_id = v_opportunity_id'));
});

test('final billing helper rechecks status, recovered-fee cap and monthly email limit', () => {
  assert.ok(migration.includes('CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_entitlement'));
  assert.ok(migration.includes("v_account.status = 'ACTIVE'"));
  assert.ok(migration.includes("v_account.status = 'PENDING' AND v_account.test_mode IS TRUE"));
  assert.ok(migration.includes('v_account.usage_cap_amount'));
  assert.ok(migration.includes('v_account.monthly_email_limit'));
  assert.ok(migration.includes('henvalt.billing_measurements'));
  assert.ok(migration.includes('henvalt.email_usage_measurements'));
  assert.ok(migration.includes("to_regprocedure('henvalt.measure_billing_entry(uuid,numeric)')"));
  assert.ok(migration.includes('MAILERSEND_BILLING_MEASUREMENT_TENANT_LOCK_PATCH_FAILED'));
});

test('consent, suppression, and privacy writers share the same identity lock', () => {
  for (const signature of [
    'apply_shopify_email_consent_update(uuid,text,text,boolean,jsonb)',
    'upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb)',
    'redact_shopify_customer_data(uuid,text,text)',
    'process_mailersend_inbound_reply(jsonb,text)',
    'process_mailersend_webhook_event(jsonb,text)',
    'unsubscribe_customer_by_token(text)',
    'prepare_one_off_test_delivery(uuid,text)',
    'reauthorize_one_off_test_delivery(uuid,text)',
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
  assert.ok(v2EgressLockMigration.includes('lock_customer_communication_identity'));
  assert.ok(v2EgressLockMigration.includes('pg_advisory_xact_lock_shared'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-global-eligibility'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-tenant:'));
  assert.ok(v2EgressLockMigration.includes('dr.recipient_reference'));
  const globalLock = v2EgressLockMigration.indexOf('henvalt:mailer-send-global-eligibility');
  const tenantLock = v2EgressLockMigration.indexOf('henvalt:mailer-send-tenant:');
  const recipientLock = v2EgressLockMigration.indexOf('lock_customer_communication_identity');
  assert.ok(globalLock >= 0 && tenantLock > globalLock && recipientLock > tenantLock);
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

test('one-off preparation and retry reset serialize before opportunity/request row locks', () => {
  const prepareStart = migration.indexOf("to_regprocedure('henvalt.prepare_one_off_test_delivery(uuid,text)')");
  const prepareBlock = migration.slice(prepareStart);
  const prepareLock = prepareBlock.indexOf('lock_customer_communication_identity(v_tenant_id, v_allowed_recipient)');
  const prepareCheck = prepareBlock.indexOf('IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id');
  assert.ok(prepareStart >= 0 && prepareLock >= 0 && prepareCheck > prepareLock);

  const retryStart = migration.indexOf("to_regprocedure('henvalt.reauthorize_one_off_test_delivery(uuid,text)')");
  const retryBlock = migration.slice(retryStart);
  const retryLock = retryBlock.indexOf('lock_customer_communication_identity(v_tenant_id, v_allowed_recipient)');
  const retryCheck = retryBlock.indexOf('IF lower(btrim(COALESCE(p_recipient');
  assert.ok(retryStart >= 0 && retryLock >= 0 && retryCheck > retryLock);
});

test('all identified order, suppression, eligibility and tenant control writers join the shared egress lock', () => {
  for (const signature of [
    "to_regprocedure('henvalt.suppress_customer_recovery(uuid,uuid,text)')",
    "to_regprocedure('henvalt.apply_eligibility(uuid,henvalt.opportunity_status)')",
    "to_regprocedure('henvalt.project_order_from_event(uuid)')",
    "to_regprocedure('henvalt.stop_recovery_after_order(uuid)')",
    "to_regprocedure('henvalt.reconcile_deferred_payment_webhooks(integer)')",
    "to_regprocedure('henvalt.deactivate_shopify_connection_on_uninstall(uuid,text,uuid,uuid)')",
    "to_regprocedure('henvalt.control_plane_update_app_preferences(text,text,jsonb)')",
    "to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)')",
    "to_regprocedure('henvalt.configure_mailersend_provider(uuid,text,text,text,text,text)')",
    "to_regprocedure('henvalt.configure_mailersend_global_provider(uuid,text,text,text,text)')",
    "to_regprocedure('henvalt.control_plane_set_billing_status(text,text,text)')",
    "to_regprocedure('henvalt.control_plane_disconnect_shop(text,uuid,uuid)')",
    "to_regprocedure('henvalt.control_plane_sync_billing_account(text,jsonb)')",
    "to_regprocedure('henvalt.control_plane_store_shopify_identity_suggestion(text,jsonb)')",
    "to_regprocedure('henvalt.authorize_delivery_request(uuid,uuid,uuid,uuid,uuid,text,text)')",
    "to_regprocedure('henvalt.redact_shopify_shop_data(uuid)')",
    "to_regprocedure('henvalt.recover_stale_interventions(integer)')",
    "to_regprocedure('henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb)')",
    "to_regprocedure('henvalt.bind_session_alias(uuid,text,text)')",
    "to_regprocedure('henvalt.upsert_canonical_event(uuid,uuid,text,henvalt.event_class,text,text,text,text,text,text,timestamp with time zone,numeric,character,jsonb,jsonb,text,uuid)')",
    "to_regprocedure('henvalt.resolve_intervention_send_failure(uuid,henvalt.intervention_status,text)')",
  ]) assert.ok(migration.includes(signature), signature);
  assert.ok(migration.includes("henvalt:mailer-send-tenant:"));
  assert.ok(migration.includes("lock_tenant_mailersend_egress"));
});


test('order projection acquires tenant eligibility lock before recipient locks', () => {
  const start = migration.indexOf("to_regprocedure('henvalt.project_order_from_event(uuid)')");
  const end = migration.indexOf('-- Paid/confirmed order attribution', start);
  const block = migration.slice(start, end);
  const tenantLock = block.indexOf('lock_tenant_mailersend_egress(v_tenant_id)');
  const recipientLock = block.indexOf('lock_customer_communication_identity_pair(v_tenant_id, v_email, v_existing_email)');
  assert.ok(start >= 0 && tenantLock >= 0 && recipientLock > tenantLock,
    'order projection must follow sender lock order: tenant before recipient');
});

test('billing and alias direct DML is revoked while email-usage and global writers are locked', () => {
  assert.ok(migration.includes('REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'));
  assert.ok(migration.includes('henvalt.billing_accounts'));
  assert.ok(migration.includes('henvalt.session_aliases'));
  assert.ok(migration.includes('guard_tenant_mailersend_egress'));
  assert.ok(migration.includes('email_usage_measurements_mailersend_egress_lock'));
  assert.ok(migration.includes('guard_communication_jurisdiction_policy_egress'));
  assert.ok(migration.includes('communication_jurisdiction_policy_egress_lock'));
  assert.ok(migration.includes('country_code_registry_mailersend_egress_lock'));
  assert.ok(migration.includes('henvalt:mailer-send-global-eligibility'));
  assert.equal(migration.includes('billing_accounts_mailersend_egress_lock'), false);
  assert.equal(migration.includes('session_aliases_mailersend_egress_lock'), false);
});
