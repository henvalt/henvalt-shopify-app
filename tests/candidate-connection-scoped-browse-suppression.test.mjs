import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql = readFileSync(
  new URL("../supabase/migrations/20261204170000_connection_scoped_browse_suppression.sql", import.meta.url),
  "utf8",
);

test("browse suppression accepts and uses the exact Shopify connection", () => {
  assert.match(sql, /p_shopify_connection_id uuid/);
  assert.match(sql, /e\.shopify_connection_id = p_shopify_connection_id/);
  assert.match(sql, /later\.shopify_connection_id = p_shopify_connection_id/);
  assert.match(sql, /ck\.shopify_connection_id = p_shopify_connection_id/);
  assert.match(sql, /s\.shopify_connection_id = p_shopify_connection_id/);
});

test("unscoped source evidence fails closed", () => {
  assert.match(sql, /p_source_event_id IS NOT NULL AND NOT EXISTS \(SELECT 1 FROM source_event\)/);
  assert.match(sql, /later\.shopify_connection_id IS NULL/);
  assert.match(sql, /ck\.shopify_connection_id IS NULL/);
  assert.match(sql, /s\.shopify_connection_id IS NULL/);
});

test("authorization passes its already-verified connection to browse suppression", () => {
  assert.ok(sql.includes("v_request.shopify_connection_id"));
  assert.ok(sql.includes("v_opportunity.metadata->>''session_reference''"));
  assert.match(sql, /BROWSE_CONNECTION_SCOPE_PATCH_ANCHOR_MISMATCH/);
});
