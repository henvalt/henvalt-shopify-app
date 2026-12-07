import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { join, relative } from "node:path";

const worker = readFileSync(new URL("../cloudflare/mailersend-egress-worker.js", import.meta.url), "utf8");
const v2Handler = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery/handler.mjs", import.meta.url), "utf8");
const v2Index = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery/index.ts", import.meta.url), "utf8");
const legacyProxy = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery/legacy-v1-session-proxy.ts", import.meta.url), "utf8");
const legacyStaging = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery-v1-session-locked/index.ts", import.meta.url), "utf8");
const v2StagingIndex = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery-v2-session-locked/index.ts", import.meta.url), "utf8");
const v2StagingHandler = readFileSync(new URL("../supabase/functions/henvalt-mailersend-delivery-v2-session-locked/handler.mjs", import.meta.url), "utf8");
const roleMigration = readFileSync(new URL("../supabase/migrations/20261207160000_mailersend_session_locked_egress_role.sql", import.meta.url), "utf8");


function sourceFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const path = join(directory, entry.name);
    return entry.isDirectory()
      ? sourceFiles(path)
      : /\.(?:js|mjs|ts|tsx|json|sql)$/.test(entry.name) ? [path] : [];
  });
}

test("Cloudflare Worker project uses the Cloudflare CLI config and pinned local build tools", () => {
  const config = readFileSync(new URL("../cloudflare/cloudflare.config.ts", import.meta.url), "utf8");
  const pkg = JSON.parse(readFileSync(new URL("../cloudflare/package.json", import.meta.url), "utf8"));
  const viteConfig = readFileSync(new URL("../cloudflare/vite.config.ts", import.meta.url), "utf8");
  assert.match(config, /defineConfig/);
  assert.match(config, /compatibilityFlags: \["nodejs_compat"\]/);
  assert.match(config, /observability:/);
  assert.equal(pkg.dependencies.pg, "8.16.3");
  assert.equal(pkg.devDependencies.cf, "1.0.0-rc.1");
  assert.equal(pkg.devDependencies.wrangler, "4.163.0");
  assert.equal(pkg.devDependencies["@cloudflare/vite-plugin"], "1.57.0");
  assert.equal(pkg.devDependencies.vite, "7.1.7");
  assert.match(viteConfig, /cloudflare\(\)/);
});

test("only the session-locked worker contains the MailerSend email POST endpoint", () => {
  const roots = ["cloudflare", "supabase/functions", "supabase/migrations", "n8n"];
  const matches = roots.flatMap((root) => sourceFiles(root)).filter((path) => {
    const source = readFileSync(path, "utf8");
    return /https:\/\/api\.mailersend\.com\/v1\/email/i.test(source);
  }).map((path) => relative(process.cwd(), path));
  assert.deepEqual(matches, ["cloudflare/mailersend-egress-worker.js"]);
  const setup = readFileSync(new URL("../supabase/functions/henvalt-mailersend-setup/index.ts", import.meta.url), "utf8");
  assert.match(setup, /api\.mailersend\.com\/v1\/domains/);
  assert.doesNotMatch(setup, /api\.mailersend\.com\/v1\/email/);
});

test("both Edge Function lineages delegate provider HTTP to the session-locked worker", () => {
  assert.match(v2Handler, /egressProxyUrl/);
  assert.match(v2Handler, /egressProxySecret/);
  assert.match(v2Handler, /mode: "v2"/);
  assert.doesNotMatch(v2Handler, /https:\/\/api\.mailersend\.com\/v1\/email/);
  assert.match(v2Index, /egressProxyUrl/);
  assert.match(v2Index, /egressProxySecret/);
  assert.match(legacyProxy, /mode: "legacy"/);
  assert.match(legacyProxy, /egressProxyUrl/);
  assert.match(legacyProxy, /egressProxySecret/);
  assert.doesNotMatch(legacyProxy, /https:\/\/api\.mailersend\.com\/v1\/email/);
  assert.equal(legacyStaging, legacyProxy, "legacy staging entrypoint must match the reviewed proxy source");
  assert.equal(v2StagingIndex, v2Index, "v2 staging entrypoint must match the reviewed index");
  assert.equal(v2StagingHandler, v2Handler, "v2 staging handler must match the reviewed handler");
});

test("worker holds customer and recipient session locks in the shared global order", () => {
  assert.match(worker, /pg_advisory_lock\(hashtextextended\(\$1, 0\)\)/);
  const customerLockCall = worker.indexOf("[customerLockKey]");
  const recipientLockCall = worker.indexOf("[identityLockKey]");
  assert.ok(customerLockCall >= 0 && recipientLockCall > customerLockCall);
  assert.match(worker, /pg_advisory_unlock\(hashtextextended\(\$1, 0\)\)/);
  assert.match(worker, /henvalt:customer-communication-customer:/);
  assert.match(worker, /henvalt:customer-communication:/);
  assert.match(worker, /customer_email/);
  assert.match(worker, /get_mailersend_delivery_recipient_for_egress/);
  assert.match(worker, /henvalt_egress\.get_mailersend_token_for_delivery/);
  assert.match(worker, /henvalt_egress\.begin_mailersend_delivery_egress_v2/);
  assert.match(worker, /https:\/\/api\.mailersend\.com\/v1\/email/);
  assert.match(worker, /finally/);
});

test("database role is restricted to identity reads and SECURITY DEFINER authorization RPCs", () => {
  assert.match(roleMigration, /CREATE ROLE henvalt_mailersend_egress\s+LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION\s+CONNECTION LIMIT 10/);
  assert.match(roleMigration, /GRANT EXECUTE ON FUNCTION henvalt_egress\.get_mailersend_delivery_recipient_for_egress/);
  assert.match(roleMigration, /RETURNS TABLE\(recipient text, customer_id uuid, customer_email text\)/);
  assert.match(roleMigration, /CUSTOMER_COMMUNICATION_CUSTOMER_LOCK_MISSING/);
  assert.doesNotMatch(roleMigration, /GRANT SELECT \(id, tenant_id, recipient_reference\)/);
  assert.match(roleMigration, /CREATE SCHEMA henvalt_egress/);
  assert.match(roleMigration, /GRANT USAGE ON SCHEMA henvalt_egress TO henvalt_mailersend_egress/);
  assert.match(roleMigration, /GRANT EXECUTE ON FUNCTION henvalt_egress\.get_mailersend_token_for_delivery/);
  assert.match(roleMigration, /GRANT EXECUTE ON FUNCTION henvalt_egress\.begin_mailersend_delivery_egress_v2/);
  assert.match(roleMigration, /PERFORM set_config\('request\.jwt\.claim\.role', 'service_role', true\)/);
  assert.match(roleMigration, /IF session_user <> 'henvalt_mailersend_egress'/);
  assert.doesNotMatch(worker, /set_config\('request\.jwt\.claim\.role'/);
  assert.doesNotMatch(roleMigration, /GRANT USAGE ON SCHEMA henvalt TO henvalt_mailersend_egress/);
  assert.doesNotMatch(roleMigration, /GRANT ALL ON ALL TABLES/);
  assert.doesNotMatch(roleMigration, /GRANT service_role TO henvalt_mailersend_egress/);
  assert.match(roleMigration, /ALTER ROLE henvalt_mailersend_egress PASSWORD '<fresh random secret>'/);
});
