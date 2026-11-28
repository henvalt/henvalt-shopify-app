import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync(
  new URL("../supabase/migrations/202611280001_delivery_retry_credential_lease.sql", import.meta.url),
  "utf8",
);

test("retry credential overload is bound to service role and generation 2/3", () => {
  assert.match(migration, /get_mailersend_token_for_delivery\([\s\S]*p_retry_job_id uuid[\s\S]*p_retry_worker_id text[\s\S]*p_generation_number integer/);
  assert.match(migration, /auth\.role\(\) IS DISTINCT FROM 'service_role'/);
  assert.match(migration, /p_generation_number NOT IN \(2, 3\)/);
  assert.match(migration, /renew_delivery_retry_job_lease\([\s\S]*p_retry_job_id[\s\S]*p_retry_worker_id[\s\S]*p_generation_number/);
});

test("provider gate and canonical Vault/eligibility lookup precede credential release", () => {
  const renew = migration.indexOf("renew_delivery_retry_job_lease");
  const gate = migration.indexOf("assert_provider_sending_enabled");
  const lookup = migration.indexOf("get_mailersend_token_for_delivery_legacy_v1");
  assert.ok(renew >= 0 && gate > renew && lookup > gate);
  assert.match(migration, /HENVALT_ONE_OFF_TEST_SEND_DISABLED/);
  assert.match(migration, /GRANT EXECUTE[\s\S]*TO service_role/);
  assert.match(migration, /REVOKE EXECUTE[\s\S]*FROM anon, authenticated/);
});
