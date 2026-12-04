import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(
  new URL("../security/candidate-edge-functions/henvalt-mailersend-delivery/index.ts", import.meta.url),
  "utf8",
);

test("delivery accepts only tenant and request identifiers from caller", () => {
  assert.match(source, /tenantId\s*=\s*body\?\.tenant_id/);
  assert.match(source, /deliveryRequestId\s*=\s*body\?\.delivery_request_id/);
  assert.doesNotMatch(source, /const recipient\s*=\s*body\./);
  assert.doesNotMatch(source, /const sender\s*=\s*body\./);
  assert.doesNotMatch(source, /const subject\s*=\s*body\./);
  assert.doesNotMatch(source, /const html\s*=\s*body\./);
  assert.doesNotMatch(source, /const textBody\s*=\s*body\./);
});

test("delivery calls authoritative authorization before credential release", () => {
  const authorize = source.indexOf("/rpc/authorize_delivery_request");
  const token = source.indexOf("/rpc/get_mailersend_token_for_delivery");
  assert.notEqual(authorize, -1);
  assert.notEqual(token, -1);
  assert.ok(authorize < token, "authorization must happen before credential release");
  assert.match(source, /authorized\.can_send !== true/);
});

test("all provider envelope fields come from authorization result", () => {
  for (const field of ["to", "from_email", "from_name", "subject", "html_body", "text_body", "reply_to"]) {
    assert.match(source, new RegExp("authorized\\." + field));
  }
  assert.match(source, /authorized\\.provider/);\n  assert.match(source, /toLowerCase\\(\\) !== "mailersend"/);
});
