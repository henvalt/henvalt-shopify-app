import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql=readFileSync(new URL("../supabase/migrations/20261204180000_connection_scoped_sender_profiles.sql",import.meta.url),"utf8");

test("sender profiles are unique per Shopify connection and inaccessible to app roles",()=>{
  assert.match(sql,/UNIQUE \(shopify_connection_id\)/);
  assert.match(sql,/ENABLE ROW LEVEL SECURITY/);
  assert.match(sql,/REVOKE ALL ON TABLE henvalt\.shopify_sender_profiles FROM PUBLIC, anon, authenticated, service_role/);
});

test("profile update and reads are keyed to the active connection, not tenant settings",()=>{
  assert.match(sql,/INSERT INTO henvalt\.shopify_sender_profiles\(tenant_id,shopify_connection_id,profile/);
  assert.match(sql,/sp\.shopify_connection_id=v_connection_id/);
  assert.match(sql,/op\.shopify_connection_id=v_connection_id/);
  assert.match(sql,/ri\.shopify_connection_id=v_connection_id/);
});

test("email footer rendering requires connection lineage and a complete connection profile",()=>{
  assert.match(sql,/render_shopify_sender_identity_footer\(p_shopify_connection_id uuid/);
  assert.match(sql,/sp\.shopify_connection_id=p_shopify_connection_id/);
  assert.match(sql,/SENDER_PROFILE_CONNECTION_REQUIRED/);
  assert.match(sql,/SHOPIFY_SENDER_PROFILE_INCOMPLETE/);
  assert.match(sql,/NEW\.intervention_id/);
});

test("legacy tenant-wide footer renderer cannot leak a shared profile",()=>{
  assert.match(sql,/SELECT COALESCE\(p_html,''\)/);
});
