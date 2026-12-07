import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const migration = readFileSync("supabase/migrations/20261205180000_mailersend_delivery_claim_leases.sql", "utf8");
const setup = readFileSync("tests/candidate-mailersend-result-reaper-race-setup.sql", "utf8");
const race = readFileSync("tests/candidate-mailersend-result-reaper-race-postgres.sh", "utf8");

const body = (name) => {
  const start = migration.indexOf("CREATE OR REPLACE FUNCTION henvalt." + name);
  assert.notEqual(start, -1, "missing function " + name);
  const end = migration.indexOf("\n$$;", start);
  assert.notEqual(end, -1, "unterminated function " + name);
  return migration.slice(start, end);
};

test("claim result and lease reaper serialize through the same parent-first lock order", () => {
  for (const name of ["record_mailersend_delivery_result_v2", "reap_stale_mailersend_delivery_claims"]) {
    const fn = body(name);
    const parentMatch = /PERFORM 1\s+FROM henvalt\.recovery_interventions[\s\S]*?FOR UPDATE/.exec(fn);
    const requestMatch = /SELECT \*[\s\S]*?INTO v_request[\s\S]*?FROM henvalt\.delivery_requests[\s\S]*?FOR UPDATE/.exec(fn);
    const attemptMatch = /SELECT \*[\s\S]*?INTO v_attempt[\s\S]*?FROM henvalt\.delivery_attempts[\s\S]*?FOR UPDATE/.exec(fn);
    assert.ok(parentMatch && requestMatch && attemptMatch, name + " must lock intervention -> request -> attempt");
    assert.ok(requestMatch.index > parentMatch.index && attemptMatch.index > requestMatch.index,
      name + " lock order must be intervention -> request -> attempt");
  }
});

test("real reaper uses SKIP LOCKED and rechecks request state after acquiring locks", () => {
  const fn = body("reap_stale_mailersend_delivery_claims");
  assert.match(fn, /FOR UPDATE SKIP LOCKED/);
  assert.match(fn, /v_request\.status <> 'PENDING'/);
  assert.match(fn, /v_request\.provider_egress_started_at IS NOT NULL/);
  assert.match(fn, /v_attempt\.egress_started_at IS NOT NULL/);
});

test("two-session race invokes real RPCs and verifies the committed terminal state", () => {
  assert.match(setup, /claim_mailersend_delivery_v2/);
  assert.match(setup, /provider_claim_expires_at=clock_timestamp\(\)-interval '1 second'/);
  assert.match(race, /henvalt\.record_mailersend_delivery_result_v2/);
  assert.match(race, /henvalt\.reap_stale_mailersend_delivery_claims/);
  assert.match(race, /pg_stat_activity/);
  assert.match(race, /\$\{DATABASE_URL:\?DATABASE_URL is required\}/);
  assert.match(race, /FOR UPDATE/);
  assert.match(race, /v_request\.status <> 'FAILED'/);
  assert.match(race, /two-session result-versus-expired-claim-reaper race passed/);
});
