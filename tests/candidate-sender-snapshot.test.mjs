import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(new URL("../supabase/migrations/20261205170000_bind_connection_scoped_sender_snapshot.sql", import.meta.url), "utf8");
const schema = readFileSync(new URL("../supabase/migrations/20261205160000_connection_scoped_sender_envelope.sql", import.meta.url), "utf8");
const authStart = migration.indexOf("CREATE OR REPLACE FUNCTION henvalt.authorize_delivery_request");
const authEnd = migration.indexOf("REVOKE ALL ON FUNCTION henvalt.authorize_delivery_request", authStart);
const auth = migration.slice(authStart, authEnd);
const tokenStart = migration.indexOf("CREATE OR REPLACE FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1");
const tokenEnd = migration.indexOf("REVOKE ALL ON FUNCTION henvalt.get_mailersend_token_for_delivery_legacy_v1", tokenStart);
const token = migration.slice(tokenStart, tokenEnd);
const markStart = migration.indexOf("CREATE OR REPLACE FUNCTION henvalt.mark_mailersend_provider_egress_started");
const markEnd = migration.indexOf("REVOKE ALL ON FUNCTION henvalt.mark_mailersend_provider_egress_started", markStart);
const mark = migration.slice(markStart, markEnd);
const resultStart = migration.indexOf("CREATE OR REPLACE FUNCTION henvalt.record_delivery_result");
const resultEnd = migration.indexOf("REVOKE ALL ON FUNCTION henvalt.record_delivery_result", resultStart);
const result = migration.slice(resultStart, resultEnd);

test("authorization snapshots the exact connection sender but remains pre-egress PENDING", () => {
  assert.ok(auth.includes("build_mailersend_delivery_envelope"));
  assert.ok(auth.includes("SET status = 'PENDING'"));
  assert.ok(!auth.includes("SET status = 'UNKNOWN'"));
  assert.ok(auth.includes("sender_envelope_sha256 = v_sender_envelope_sha256"));
  assert.ok(auth.includes("sender_profile_version"));
});

test("credential lookup and assertion use the same exact connection snapshot", () => {
  assert.ok(token.includes("si.id = dr.sender_identity_id"));
  assert.ok(token.includes("si.shopify_connection_id = dr.shopify_connection_id"));
  assert.ok(token.includes("sp.profile_version = dr.sender_profile_version"));
  assert.match(token, /dr\.status\s*=\s*'PENDING'/);
  assert.ok(token.includes("c.shopify_connection_id = dr.shopify_connection_id"));
  assert.ok(token.includes("ri.shopify_connection_id = dr.shopify_connection_id"));
  assert.ok(token.includes("rs.shopify_connection_id = dr.shopify_connection_id"));
  assert.ok(token.includes("o.shopify_connection_id = dr.shopify_connection_id"));
  assert.ok(token.includes("active_sc.id = dr.shopify_connection_id"));
  assert.ok(token.includes("sender_envelope_sha256"));
  assert.ok(migration.includes("si.id = dr.sender_identity_id"));
  assert.ok(migration.includes("sp.profile_version = dr.sender_profile_version"));
  assert.ok(migration.includes("s.sender_envelope->>'html_body' = p_html_body"));
});

test("UNKNOWN is entered only with the durable provider-egress marker", () => {
  assert.ok(mark.includes("v_request.status <> 'PENDING'"));
  assert.ok(mark.includes("SET status='UNKNOWN'"));
  assert.ok(mark.includes("provider_egress_started_at=clock_timestamp()"));
  assert.ok(schema.includes("delivery_requests_provider_outcome_requires_egress"));
  assert.ok(schema.includes("OLD.status <> 'PENDING' OR NEW.status <> 'PENDING'"));
});

test("pre-provider failure is the only result allowed before egress", () => {
  assert.ok(result.includes("v_current_state = 'PENDING'"));
  assert.ok(result.includes("p_state NOT IN ('FAILED','REJECTED')"));
  assert.ok(result.includes("henvalt_delivery_stage"));
  assert.ok(result.includes("v_current_state = 'UNKNOWN' AND v_provider_egress_started_at IS NULL"));
});

test("per-connection provider setup cannot mutate a scoped identity through the legacy RPC", () => {
  assert.ok(migration.includes("shopify_connection_id IS NULL"));
  assert.ok(migration.includes("configure_mailersend_connection_provider"));
  assert.ok(migration.includes("provider_config_shared"));
  assert.ok(migration.includes("MAILERSEND_SHARED_PROVIDER_DOMAIN_MISMATCH"));
});
