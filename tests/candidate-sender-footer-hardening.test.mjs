import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(new URL("../supabase/migrations/20261206120000_harden_sender_footer_marker_handling.sql", import.meta.url), "utf8");
const source = readFileSync(new URL("../supabase/migrations/20261204180000_connection_scoped_sender_profiles.sql", import.meta.url), "utf8");

test("sender footer remediation rejects reserved markers instead of stripping HTML with regex", () => {
  assert.match(migration, /position\('data-henvalt-sender-footer' in lower\(v_html\)\) > 0/);
  assert.match(migration, /SENDER_FOOTER_RESERVED_MARKER_INVALID/);
  assert.match(migration, /SENDER_FOOTER_RENDERER_PATCH_ANCHOR_MISMATCH/);
  const rendererReplacement = migration.split("v_new := $new$")[1].split("$new$;")[0];
  assert.doesNotMatch(rendererReplacement, /regexp_replace/);
});

test("profile updates no longer rewrite stored message bodies using a footer regex", () => {
  assert.ok(migration.includes(String.raw`UPDATE henvalt\.messages m`));
  assert.match(migration, /SET body=regexp_replace/);
  assert.match(migration, /SENDER_PROFILE_MESSAGE_CLEANUP_PATCH_ANCHOR_MISMATCH/);
  assert.match(migration, /Stored message bodies are immutable here/);
  assert.match(source, /UPDATE henvalt\.messages m/);
});

test("connection-scoped sender profile requirements remain fail-closed", () => {
  assert.match(source, /sp\.shopify_connection_id=p_shopify_connection_id/);
  assert.match(source, /sp\.complete IS TRUE/);
  assert.match(source, /sp\.postal_address_present IS TRUE/);
  assert.match(source, /sc\.active IS TRUE/);
  assert.match(source, /SENDER_PROFILE_CONNECTION_REQUIRED/);
});
