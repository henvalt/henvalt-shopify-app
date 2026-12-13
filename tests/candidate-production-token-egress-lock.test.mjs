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

test('global, tenant, recipient and billing checks precede the final delivery claim', () => {
  const start = migration.indexOf("v_oid := to_regprocedure('henvalt.get_mailersend_token_for_delivery");
  const block = migration.slice(start);
  const injected = block.slice(block.indexOf('$anchor$'));
  const globalLock = injected.indexOf('henvalt:mailer-send-global-eligibility');
  const tenantLock = injected.indexOf('henvalt:mailer-send-tenant:');
  const recipientLock = injected.indexOf('PERFORM henvalt.lock_customer_communication_identity');
  const customerShare = injected.indexOf('FOR SHARE OF c');
  const reservation = injected.indexOf('IF NOT henvalt.reserve_mailersend_email_usage_slot(');
  const claim = injected.indexOf('UPDATE henvalt.delivery_requests dr');
  assert.ok(start >= 0);
  assert.ok(globalLock >= 0 && tenantLock > globalLock && recipientLock > tenantLock);
  assert.ok(customerShare > recipientLock && reservation > customerShare && claim > reservation);
  assert.ok(injected.includes('pg_advisory_xact_lock_shared'));
  assert.ok(injected.includes('lower(btrim(dr.recipient_reference)) = v_recipient_email'));
  assert.ok(injected.includes('dr.opportunity_id = v_opportunity_id'));
});

test('final billing helper rechecks status, recovered-fee cap and monthly email limit', () => {
  assert.ok(migration.includes('CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_entitlement'));
  assert.ok(migration.includes("SET search_path = ''"));
  assert.ok(migration.includes("v_account.status = 'ACTIVE'"));
  assert.ok(migration.includes("v_account.status = 'PENDING' AND v_account.test_mode IS TRUE"));
  assert.ok(migration.includes('v_account.usage_cap_amount'));
  assert.ok(migration.includes('v_account.monthly_email_limit'));
  assert.ok(migration.includes('henvalt.billing_measurements'));
  assert.ok(migration.includes('henvalt.email_usage_measurements'));
  assert.ok(migration.includes('henvalt.mailersend_email_usage_reservations'));
  assert.ok(migration.includes('reserve_mailersend_email_usage_slot'));
  assert.ok(migration.includes('DELIVERY_MONTHLY_USAGE_RESERVATION_DENIED'));
  assert.ok(migration.includes('MAILERSEND_USAGE_RESERVATION_RESULT_PATCH_FAILED'));
  assert.ok(migration.includes("to_regprocedure('henvalt.measure_billing_entry(uuid,numeric)')"));
  assert.ok(migration.includes('MAILERSEND_BILLING_MEASUREMENT_TENANT_LOCK_PATCH_FAILED'));
});

test('consent, suppression, and privacy writers share the recipient identity lock', () => {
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
  const webhookStart = migration.indexOf("to_regprocedure('henvalt.process_mailersend_webhook_event(jsonb,text)')");
  const webhookEnd = migration.indexOf('-- Public unsubscribe', webhookStart);
  const webhookBlock = migration.slice(webhookStart, webhookEnd);
  const tenantLock = webhookBlock.indexOf('lock_tenant_mailersend_egress(v_tenant)');
  const recipientLock = webhookBlock.indexOf('lock_customer_communication_identity(v_tenant, v_email)');
  assert.ok(webhookStart >= 0 && tenantLock >= 0 && recipientLock > tenantLock);
});

test('order projection locks tenant first, then both current and previous order emails', () => {
  const start = migration.indexOf("to_regprocedure('henvalt.project_order_from_event(uuid)')");
  const end = migration.indexOf('-- Paid/confirmed order attribution', start);
  const block = migration.slice(start, end);
  assert.ok(start >= 0);
  assert.ok(block.includes('lock_tenant_mailersend_egress(v_tenant_id)'));
  assert.ok(block.includes('SELECT lower(c.email) INTO v_existing_email'));
  assert.ok(block.includes('lock_customer_communication_identity_pair(v_tenant_id, v_email, v_existing_email)'));
  assert.ok(block.includes('existing order email has been read'));
});

test('billing measurement writer takes tenant lock before ledger row lock', () => {
  const start = migration.indexOf("to_regprocedure('henvalt.measure_billing_entry(uuid,numeric)')");
  const block = migration.slice(start);
  const tenantLock = block.indexOf('lock_tenant_mailersend_egress(v_tenant_id)');
  const rowLock = block.indexOf('FOR UPDATE;', tenantLock);
  assert.ok(start >= 0 && tenantLock >= 0 && rowLock > tenantLock);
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

test('identified order, suppression, eligibility and tenant-control writers join the shared egress lock', () => {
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
  ]) {
    assert.ok(migration.includes(signature), signature);
  }
  assert.ok(migration.includes('henvalt:mailer-send-tenant:'));
  assert.ok(migration.includes('lock_tenant_mailersend_egress'));
  assert.ok(migration.includes("upper(p_event_type) IN (''PAGE_VIEWED'',''PRODUCT_VIEWED'',''PRODUCT_ADDED_TO_CART'',''CHECKOUT_STARTED'')"));
});

const reservationMigration = readFileSync(
  new URL('../supabase/migrations/20261207160000_mailersend_monthly_email_reservations.sql', import.meta.url),
  'utf8',
);
const v2Migration = readFileSync(
  new URL('../supabase/migrations/20261205180000_mailersend_delivery_claim_leases.sql', import.meta.url),
  'utf8',
);
const v2EgressLockMigration = readFileSync(
  new URL('../supabase/migrations/20261207150000_v2_mailersend_final_egress_identity_lock.sql', import.meta.url),
  'utf8',
);

test('v2 final-egress candidate takes global, tenant and recipient locks before lifecycle row locks', () => {
  assert.ok(v2EgressLockMigration.includes("to_regprocedure(\n    'henvalt.begin_mailersend_delivery_egress_v2("));
  assert.ok(v2EgressLockMigration.includes('V2_FINAL_EGRESS_RPC_MISSING'));
  assert.ok(v2EgressLockMigration.includes('lock_customer_communication_identity'));
  assert.ok(v2EgressLockMigration.includes('pg_advisory_xact_lock_shared'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-global-eligibility'));
  assert.ok(v2EgressLockMigration.includes('henvalt:mailer-send-tenant:'));
  assert.ok(v2EgressLockMigration.includes('dr.recipient_reference'));
  assert.ok(v2EgressLockMigration.includes('v_anchor'));
  const start = v2Migration.indexOf('CREATE OR REPLACE FUNCTION henvalt.begin_mailersend_delivery_egress_v2');
  const end = v2Migration.indexOf('CREATE OR REPLACE FUNCTION henvalt.record_mailersend_delivery_result_v2', start);
  const fn = v2Migration.slice(start, end);
  assert.ok(fn.indexOf('SELECT dr.intervention_id') < fn.indexOf('FOR UPDATE'));
  assert.ok(fn.includes('mark_mailersend_provider_egress_started'));
});

test('v2 final-egress lock is transaction-scoped, not held over HTTP', () => {
  assert.ok(v2EgressLockMigration.includes('released when this RPC commits'));
  assert.ok(v2EgressLockMigration.includes('does not hold a lock across MailerSend network I/O'));
});

test('one-off preparation and retry reset inject recipient locks before validation', () => {
  assert.ok(migration.includes(
    String.raw`PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_allowed_recipient);\n\n  IF p_opportunity_id IS DISTINCT FROM v_allowed_opportunity_id`
  ));
  assert.ok(migration.includes(
    String.raw`PERFORM henvalt.lock_customer_communication_identity(v_tenant_id, v_allowed_recipient);\n\n  IF lower(btrim(COALESCE(p_recipient`
  ));
});

test('candidate explicitly documents that session locks span HTTP, but transaction locks do not', () => {
  assert.ok(migration.includes('token-returning RPC'));
  assert.ok(migration.includes('Candidate only'));
  assert.ok(v2EgressLockMigration.includes('does not hold a lock across MailerSend network I/O'));
});

test('monthly email reservations and usage measurements share one lock without tenant-lock upgrades', () => {
  assert.ok(migration.includes('CREATE OR REPLACE FUNCTION henvalt.reserve_mailersend_email_usage_slot'));
  assert.ok(migration.includes('mailer-send-usage-reservation:'));
  assert.ok(migration.includes("state IN ('RESERVED','CONSUMED','RELEASED')"));
  assert.ok(migration.includes('record_delivery_result'));
  assert.ok(migration.includes('measure_email_usage_after_attempt'));
  assert.ok(migration.includes('da.delivery_request_id = NEW.delivery_request_id'));
  assert.ok(migration.includes('MAILERSEND_EMAIL_USAGE_PER_REQUEST_DEDUPE_PATCH_FAILED'));
  const guardStart = reservationMigration.indexOf('CREATE OR REPLACE FUNCTION henvalt.guard_tenant_mailersend_egress');
  const guardEnd = reservationMigration.indexOf('$function$;', guardStart);
  const usageGuard = reservationMigration.slice(guardStart, guardEnd);
  assert.ok(usageGuard.includes('pg_catalog.pg_advisory_xact_lock'));
  assert.ok(usageGuard.includes('henvalt:mailer-send-usage-reservation:'));
  assert.equal(usageGuard.includes('lock_tenant_mailersend_egress'), false);
  assert.ok(reservationMigration.includes("dr.status = 'PENDING'"));
  assert.ok(reservationMigration.includes('dr.current_attempt_id IS NOT NULL'));
  assert.ok(reservationMigration.includes('reserve_mailersend_email_usage_slot'));
  assert.ok(reservationMigration.includes("state='RELEASED'"));
  assert.ok(reservationMigration.includes("v_anchor := 'COALESCE(v_account.activated_at, now())'"));
  assert.ok(reservationMigration.includes("v_replacement := 'COALESCE(v_account.activated_at, v_account.created_at)'"));
  assert.ok(reservationMigration.includes('stable billing-account creation'));
  assert.ok(reservationMigration.includes('CREATE TRIGGER billing_accounts_mailersend_egress_lock'));
  assert.ok(migration.includes('ON TABLE henvalt.delivery_attempts'));
  assert.ok(migration.includes('FROM PUBLIC, anon, authenticated, service_role'));
  const billingGuardStart = reservationMigration.indexOf('CREATE OR REPLACE FUNCTION henvalt.guard_billing_account_mailersend_egress');
  const billingGuardEnd = reservationMigration.indexOf('$function$;', billingGuardStart);
  const billingGuard = reservationMigration.slice(billingGuardStart, billingGuardEnd);
  assert.ok(billingGuard.includes('henvalt.lock_tenant_mailersend_egress'));
});
