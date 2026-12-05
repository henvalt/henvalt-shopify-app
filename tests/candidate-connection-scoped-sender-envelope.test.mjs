import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql = readFileSync(new URL("../supabase/migrations/20261205160000_connection_scoped_sender_envelope.sql", import.meta.url), "utf8");
const helper = sql.split("CREATE OR REPLACE FUNCTION henvalt.build_mailersend_delivery_envelope")[1];

test("sender identities are connection-scoped while provider configuration can be shared", () => {
  assert.ok(sql.includes("ADD COLUMN IF NOT EXISTS shopify_connection_id uuid"));
  assert.ok(sql.includes("sending_identities_one_active_identity_per_connection_channel"));
  assert.ok(sql.includes("sending_identities_provider_config_tenant_fkey"));
  assert.ok(sql.includes("provider_configs_id_tenant_unique"));
  assert.ok(helper.includes("si.shopify_connection_id = sc.id"));
  assert.ok(helper.includes("pc.id = si.provider_config_id"));
  assert.ok(helper.includes("sp.shopify_connection_id = sc.id"));
  assert.ok(helper.includes("dr.shopify_connection_id IS NOT NULL"));
});

test("sender envelope binds connection, identity, profile version, provider config and rendered content", () => {
  for (const field of [
    "shopify_connection_id",
    "sending_identity_id",
    "sender_profile_id",
    "sender_profile_version",
    "provider_config_id",
    "sender_identity_updated_at",
    "provider_config_updated_at",
    "html_body",
    "text_body",
  ]) assert.ok(helper.includes("'" + field + "'"));
  assert.ok(sql.includes("delivery_requests_sender_identity_connection_fkey"));
  assert.ok(sql.includes("delivery_requests_sender_profile_connection_fkey"));
  assert.ok(sql.includes("sender_envelope_sha256"));
  assert.ok(sql.includes("DELIVERY_SENDER_ENVELOPE_IMMUTABLE"));
});

test("legacy unscoped identities cannot be selected by the envelope resolver", () => {
  assert.ok(helper.includes("si.shopify_connection_id = sc.id"));
  assert.ok(helper.includes("JOIN henvalt.shopify_connections sc"));
  assert.ok(helper.includes("JOIN henvalt.shopify_sender_profiles sp"));
  assert.ok(!helper.includes("WHERE tenant_id = p_tenant_id AND channel = 'EMAIL'"));
});
