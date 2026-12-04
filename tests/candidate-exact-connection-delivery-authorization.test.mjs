import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const sql = readFileSync(new URL("../supabase/migrations/20261204150000_authorize_delivery_on_exact_shopify_connection.sql", import.meta.url), "utf8");

test("request and active connection are exact and non-null", () => {
  assert.match(sql, /v_request\.shopify_connection_id IS NULL/);
  assert.match(sql, /WHERE id = v_request\.shopify_connection_id AND tenant_id = p_tenant_id AND active IS TRUE/);
});

test("intervention, sequence and opportunity match the request connection and parent opportunity", () => {
  assert.match(sql, /v_intervention\.shopify_connection_id IS DISTINCT FROM v_request\.shopify_connection_id/);
  assert.match(sql, /v_sequence\.shopify_connection_id IS DISTINCT FROM v_request\.shopify_connection_id/);
  assert.match(sql, /v_opportunity\.shopify_connection_id IS DISTINCT FROM v_request\.shopify_connection_id/);
  assert.match(sql, /v_intervention\.opportunity_id IS DISTINCT FROM p_opportunity_id/);
  assert.match(sql, /v_intervention\.sequence_id IS DISTINCT FROM p_recovery_id/);
  assert.match(sql, /v_sequence\.opportunity_id IS DISTINCT FROM p_opportunity_id/);
});

test("customer and checkout match the request connection", () => {
  assert.match(sql, /v_customer\.shopify_connection_id IS DISTINCT FROM v_request\.shopify_connection_id/);
  assert.match(sql, /v_checkout\.shopify_connection_id IS DISTINCT FROM v_request\.shopify_connection_id/);
});

test("checkout and opportunity cannot identify different customers", () => {
  assert.ok(sql.includes("v_checkout.customer_id IS DISTINCT FROM v_opportunity.customer_id"));
  assert.ok(sql.includes("CHECKOUT_CUSTOMER_MISMATCH"));
});

test("conversion and cart-advance suppression are scoped to the same connection", () => {
  assert.ok((sql.match(/o\.shopify_connection_id = v_request\.shopify_connection_id/g) || []).length >= 3);
  assert.match(sql, /ck\.shopify_connection_id = v_request\.shopify_connection_id/);
  assert.match(sql, /ck\.shopify_connection_id IS NULL/);
  assert.ok((sql.match(/o\.shopify_connection_id IS NULL/g) || []).length >= 3);
  assert.match(sql, /UNSCOPED_ORDER_REQUIRES_REVIEW/);
  assert.match(sql, /UNSCOPED_CHECKOUT_REQUIRES_REVIEW/);
});

test("shop-domain-only lookup is not used as authorization", () => {
  assert.doesNotMatch(sql, /lower\(sc\.shop_domain\) = lower\(COALESCE\(v_opportunity\.metadata/);
  assert.doesNotMatch(sql, /lower\(sc\.shop_domain\) = lower\(v_opportunity\.metadata/);
});
