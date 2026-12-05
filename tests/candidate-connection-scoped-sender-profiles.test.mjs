import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql=readFileSync(new URL("../supabase/migrations/20261204180000_connection_scoped_sender_profiles.sql",import.meta.url),"utf8");

test("sender profiles are unique per Shopify connection and inaccessible to app roles",()=>{
  assert.ok(sql.includes("UNIQUE (shopify_connection_id)"));
  assert.ok(sql.includes("ENABLE ROW LEVEL SECURITY"));
  assert.ok(sql.includes("REVOKE ALL ON TABLE henvalt.shopify_sender_profiles FROM PUBLIC, anon, authenticated, service_role"));
});

test("profile update and reads are keyed to the active connection, not tenant settings",()=>{
  assert.ok(sql.includes("INSERT INTO henvalt.shopify_sender_profiles(tenant_id,shopify_connection_id,profile"));
  assert.ok(sql.includes("sp.shopify_connection_id=v_connection_id"));
  assert.ok(sql.includes("op.shopify_connection_id=v_connection_id"));
  assert.ok(sql.includes("ri.shopify_connection_id=v_connection_id"));
});

test("email footer rendering requires connection lineage and a complete connection profile",()=>{
  assert.ok(sql.includes("render_shopify_sender_identity_footer(\n  p_shopify_connection_id uuid"));
  assert.ok(sql.includes("sp.shopify_connection_id=p_shopify_connection_id"));
  assert.ok(sql.includes("SENDER_PROFILE_CONNECTION_REQUIRED"));
  assert.ok(sql.includes("SHOPIFY_SENDER_PROFILE_INCOMPLETE"));
  assert.ok(sql.includes("sp.postal_address_present IS TRUE"));
  assert.ok(sql.includes("sp.confirmed_at IS NOT NULL"));
  assert.ok(sql.includes("regexp_replace("));
  assert.ok(!sql.includes("IF position('data-henvalt-sender-footer=\\"v1\\"' in v_html)>0 THEN"));
  assert.ok(sql.includes("NEW.intervention_id"));
});

test("legacy tenant-wide footer renderer cannot leak a shared profile",()=>{
  assert.ok(sql.includes("SELECT COALESCE(p_html,'')"));
});
