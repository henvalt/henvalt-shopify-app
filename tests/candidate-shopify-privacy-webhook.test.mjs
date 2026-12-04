import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(
  new URL("../security/candidate-edge-functions/henvalt-shopify-privacy/index.ts", import.meta.url),
  "utf8",
);

test("privacy webhook persists a signed, shop-identity-bound receipt", () => {
  assert.match(source, /x-shopify-hmac-sha256/);
  assert.match(source, /x-shopify-shop-domain/);
  assert.match(source, /x-shopify-shop-id/);
  assert.match(source, /persist_shopify_privacy_request/);
  assert.match(source, /p_signed_payload_hash:\s*signedPayloadHash/);
  assert.match(source, /shop_domain=eq\./);
  assert.match(source, /shopify_shop_id=eq\./);
});

test("privacy webhook never invokes tenant-wide export, redaction, or deletion", () => {
  assert.doesNotMatch(source, /rpc\(["'](export_shopify_customer_data|redact_shopify_customer_data|redact_shopify_shop_data)["']/);
  assert.doesNotMatch(source, /delete from henvalt\.tenants/i);
  assert.match(source, /No inline export, redaction, or tenant deletion/);
});
