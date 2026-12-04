import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(
  new URL("../security/candidate-edge-functions/henvalt-shopify-privacy/index.ts", import.meta.url),
  "utf8",
);

test("privacy webhook verifies HMAC and uses signed shop identity", () => {
  assert.match(source, /x-shopify-hmac-sha256/);
  assert.match(source, /x-shopify-shop-domain/);
  assert.match(source, /payload\.shop_id/);
  assert.match(source, /p_signed_payload_hash:\s*signedPayloadHash/);
  assert.match(source, /shop_domain=eq\./);
  assert.match(source, /shopify_shop_id=eq\./);
  assert.doesNotMatch(source, /x-shopify-shop-id/);\n  assert.ok(source.indexOf("verifyHmac(raw, hmac)") < source.indexOf("/rest/v1/rpc/persist_shopify_privacy_request"));\n  assert.match(source, /crypto\.subtle\.digest\(\s*"SHA-256"/);
});

test("privacy receipt minimizes payload and never invokes tenant-wide operations", () => {
  assert.match(source, /p_payload:\s*minimalPayload/);
  assert.doesNotMatch(source, /rpc\(["'](export_shopify_customer_data|redact_shopify_customer_data|redact_shopify_shop_data)["']/);
  assert.doesNotMatch(source, /delete\s+from\s+henvalt\.tenants/i);
  assert.match(source, /Processing is delegated to the leased queue worker/);
});
