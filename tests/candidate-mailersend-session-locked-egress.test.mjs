import test from "node:test";
import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import { createMailerSendEgressHandler } from "../cloudflare/mailersend-egress-worker.js";

globalThis.crypto ??= webcrypto;

const TENANT = "11111111-1111-4111-8111-111111111111";
const REQUEST = "22222222-2222-4222-8222-222222222222";
const ATTEMPT = "33333333-3333-4333-8333-333333333333";
const SECRET = "synthetic-egress-secret";
const TOKEN = "synthetic-mailersend-provider-token-123";
const CLAIM = "a".repeat(64);
const MESSAGE = {
  from: { email: "recovery@example.invalid", name: "HENVALT" },
  to: [{ email: "Customer@Example.invalid" }],
  subject: "Recovery message",
  text: "Synthetic body",
};
const NOW = 1_797_000_000_000;

function makeClientHarness({ fenceAllowed = true, token = TOKEN, recipientChangesAfterLock = false } = {}) {
  const calls = [];
  let identityReads = 0;
  class FakeClient {
    constructor(options) { calls.push({ kind: "construct", options }); }
    async connect() { calls.push({ kind: "connect" }); }
    async query(sql, params = []) {
      calls.push({ kind: "query", sql, params });
      if (sql === "BEGIN" || sql === "COMMIT" || sql === "ROLLBACK" || sql.includes("set_config(")) return { rows: [] };
      if (sql.includes("get_mailersend_delivery_recipient_for_egress")) {
        identityReads++;
        const recipient = recipientChangesAfterLock && identityReads > 1
          ? "new-address@example.invalid"
          : "customer@example.invalid";
        return { rows: [{
          recipient,
          customer_id: "44444444-4444-4444-8444-444444444444",
          customer_email: recipient,
        }] };
      }
      if (sql.includes("pg_advisory_lock")) return { rows: [{ pg_advisory_lock: "" }] };
      if (sql.includes("get_mailersend_token_for_delivery(")) return { rows: [{ provider_token: token }] };
      if (sql.includes("begin_mailersend_delivery_egress_v2")) return { rows: [{ allowed: fenceAllowed }] };
      if (sql.includes("pg_advisory_unlock")) return { rows: [{ pg_advisory_unlock: true }] };
      throw new Error("unexpected SQL: " + sql);
    }
    async end() { calls.push({ kind: "end" }); }
  }
  return { Client: FakeClient, calls };
}

async function sign(rawBody, timestamp = String(Math.floor(NOW / 1000))) {
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(timestamp + "." + rawBody));
  const signature = [...new Uint8Array(digest)].map((v) => v.toString(16).padStart(2, "0")).join("");
  return { timestamp, signature };
}

async function makeRequest(body, { timestamp, signature } = {}) {
  const rawBody = JSON.stringify(body);
  const signed = timestamp && signature ? { timestamp, signature } : await sign(rawBody);
  return new Request("https://egress.invalid/send", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-henvalt-egress-timestamp": signed.timestamp,
      "x-henvalt-egress-signature": signed.signature,
    },
    body: rawBody,
  });
}

function legacyBody() {
  return { mode: "legacy", tenant_id: TENANT, delivery_request_id: REQUEST, message: MESSAGE };
}
function v2Body() {
  return {
    mode: "v2", tenant_id: TENANT, delivery_request_id: REQUEST, attempt_id: ATTEMPT,
    claim_token: CLAIM, fence_epoch: 7, provider_token: TOKEN,
    retry_job_id: null, retry_worker_id: null, generation_number: null, message: MESSAGE,
  };
}

test("legacy egress holds the exact recipient session lock from token authorization through provider response", async () => {
  const db = makeClientHarness();
  const events = [];
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client,
    now: () => NOW,
    fetchImpl: async (url, init) => {
      events.push("provider");
      assert.equal(url, "https://api.mailersend.com/v1/email");
      assert.equal(init.headers.authorization, "Bearer " + TOKEN);
      return new Response(JSON.stringify({ message: "accepted" }), { status: 202 });
    },
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 202, JSON.stringify(await res.clone().json()));
  const sql = db.calls.filter((c) => c.kind === "query");
  const identityReads = sql.filter((c) => c.sql.includes("get_mailersend_delivery_recipient_for_egress"));
  assert.equal(identityReads.length, 2);
  assert.deepEqual(identityReads[0].params, [TENANT, REQUEST]);
  assert.deepEqual(identityReads[1].params, [TENANT, REQUEST]);
  const lockCalls = sql.filter((c) => c.sql.includes("pg_advisory_lock"));
  const tokenIndex = sql.findIndex((c) => c.sql.includes("get_mailersend_token_for_delivery("));
  const unlockCalls = sql.filter((c) => c.sql.includes("pg_advisory_unlock"));
  assert.equal(lockCalls.length, 2);
  assert.ok(tokenIndex > sql.indexOf(lockCalls[1]));
  assert.equal(unlockCalls.length, 2);
  assert.deepEqual(lockCalls.map(c => c.params[0]), [
    "henvalt:customer-communication-customer:" + TENANT + ":44444444-4444-4444-8444-444444444444",
    "henvalt:customer-communication:" + TENANT + ":customer@example.invalid",
  ]);
  assert.deepEqual(events, ["provider"]);
  assert.equal(db.calls.at(-1).kind, "end");
});

test("worker rejects extra to/cc/bcc recipients outside the locked identity", async (t) => {
  for (const mutate of [
    (message) => { message.to.push({ email: "other@example.invalid" }); },
    (message) => { message.cc = [{ email: "other@example.invalid" }]; },
    (message) => { message.bcc = [{ email: "other@example.invalid" }]; },
    (message) => { message.cc = { email: "other@example.invalid" }; },
    (message) => { message.bcc = { email: "other@example.invalid" }; },
  ]) {
    await t.test("extra recipient rejected", async () => {
      const db = makeClientHarness();
      let providerCalls = 0;
      const handler = createMailerSendEgressHandler({
        ClientImpl: db.Client, now: () => NOW,
        fetchImpl: async () => { providerCalls++; return new Response("unexpected"); },
      });
      const body = legacyBody();
      body.message = structuredClone(MESSAGE);
      mutate(body.message);
      const res = await handler(await makeRequest(body), {
        DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
        EGRESS_PROXY_SECRET: SECRET,
        RUNTIME_ENV: "test",
      });
      assert.equal(res.status, 409);
      assert.equal(providerCalls, 0);
      assert.equal(db.calls.some((call) => call.kind === "query" && call.sql.includes("pg_advisory_lock")), false);
    });
  }
});

test("v2 final-fence rejection produces zero provider calls and releases the session lock", async () => {
  const db = makeClientHarness({ fenceAllowed: false });
  let providerCalls = 0;
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client, now: () => NOW,
    fetchImpl: async () => { providerCalls++; return new Response("unexpected"); },
  });
  const res = await handler(await makeRequest(v2Body()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 409);
  assert.equal(providerCalls, 0);
  assert.ok(db.calls.some((c) => c.kind === "query" && c.sql.includes("pg_advisory_unlock")));
});

test("v2 accepted fence sends only while session lock is held", async () => {
  const db = makeClientHarness({ fenceAllowed: true });
  let providerCalls = 0;
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client, now: () => NOW,
    fetchImpl: async () => {
      providerCalls++;
      const queries = db.calls.filter((c) => c.kind === "query");
      assert.ok(queries.some((c) => c.sql.includes("pg_advisory_lock")));
      assert.ok(queries.some((c) => c.sql === "COMMIT"));
      assert.ok(!queries.some((c) => c.sql.includes("pg_advisory_unlock")));
      return new Response(JSON.stringify({ message: "accepted" }), { status: 202 });
    },
  });
  const res = await handler(await makeRequest(v2Body()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 202);
  assert.equal(providerCalls, 1);
});

test("invalid signature, transaction-pooler port, and denied legacy token fail closed", async (t) => {
  await t.test("invalid signature", async () => {
    let clients = 0;
    class NeverClient { constructor() { clients++; } }
    const handler = createMailerSendEgressHandler({ ClientImpl: NeverClient, now: () => NOW });
    const req = await makeRequest(legacyBody(), { timestamp: String(NOW / 1000), signature: "0".repeat(64) });
    const res = await handler(req, { DATABASE_URL: "postgresql://x:y@pooler:5432/postgres", EGRESS_PROXY_SECRET: SECRET });
    assert.equal(res.status, 401);
    assert.equal(clients, 0);
  });
  await t.test("transaction pooler port", async () => {
    const db = makeClientHarness();
    const handler = createMailerSendEgressHandler({ ClientImpl: db.Client, now: () => NOW });
    const res = await handler(await makeRequest(legacyBody()), {
      DATABASE_URL: "postgresql://x:y@pooler:6543/postgres", EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
    });
    assert.equal(res.status, 503);
    assert.equal(db.calls.length, 0);
  });
  await t.test("legacy token denied", async () => {
    const db = makeClientHarness({ token: "" });
    let providerCalls = 0;
    const handler = createMailerSendEgressHandler({
      ClientImpl: db.Client, now: () => NOW, fetchImpl: async () => { providerCalls++; },
    });
    const res = await handler(await makeRequest(legacyBody()), {
      DATABASE_URL: "postgresql://x:y@pooler:5432/postgres", EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
    });
    assert.equal(res.status, 409);
    assert.equal(providerCalls, 0);
  });
});


test("recipient identity changing before lock acquisition fails closed", async () => {
  const db = makeClientHarness({ recipientChangesAfterLock: true });
  let providerCalls = 0;
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client, now: () => NOW,
    fetchImpl: async () => { providerCalls++; return new Response("unexpected"); },
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 409);
  assert.equal(providerCalls, 0);
  const queries = db.calls.filter((c) => c.kind === "query");
  const lockIndex = queries.findIndex((c) => c.sql.includes("pg_advisory_lock"));
  const identityIndexes = queries.map((c, i) => c.sql.includes("SELECT lower(btrim(recipient_reference))") ? i : -1).filter(i => i >= 0);
  assert.equal(identityIndexes.length, 2);
  assert.ok(identityIndexes[0] < lockIndex && identityIndexes[1] > lockIndex);
  assert.ok(queries.some((c) => c.sql.includes("pg_advisory_unlock")));
});

test("provider transport ambiguity is not retried and session lock is still released", async () => {
  const db = makeClientHarness();
  let providerCalls = 0;
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client, now: () => NOW,
    fetchImpl: async () => { providerCalls++; throw new Error("synthetic timeout"); },
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://x:y@pooler:5432/postgres", EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 502);
  assert.equal(providerCalls, 1);
  assert.ok(db.calls.some((c) => c.kind === "query" && c.sql.includes("pg_advisory_unlock")));
});

test("production DB connection enforces TLS even when the supplied URL includes sslmode=require", async () => {
  const db = makeClientHarness();
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client,
    now: () => NOW,
    fetchImpl: async () => new Response(JSON.stringify({ message: "accepted" }), { status: 202 }),
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres?sslmode=require&application_name=henvalt",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "production",
  });
  assert.equal(res.status, 202);
  const options = db.calls.find((call) => call.kind === "construct").options;
  const connectionUrl = new URL(options.connectionString);
  assert.equal(connectionUrl.searchParams.has("sslmode"), false);
  assert.equal(connectionUrl.searchParams.get("application_name"), "henvalt");
  assert.deepEqual(options.ssl, { rejectUnauthorized: true });
});

test("optional Supabase root CA is passed to node-postgres without disabling verification", async () => {
  const db = makeClientHarness();
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client,
    now: () => NOW,
    fetchImpl: async () => new Response(JSON.stringify({ message: "accepted" }), { status: 202 }),
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    DATABASE_CA_CERT: "-----BEGIN CERTIFICATE-----\nsynthetic-root-ca\n-----END CERTIFICATE-----",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "production",
  });
  assert.equal(res.status, 202);
  const options = db.calls.find((call) => call.kind === "construct").options;
  assert.equal(options.ssl.rejectUnauthorized, true);
  assert.equal(options.ssl.ca, "-----BEGIN CERTIFICATE-----\nsynthetic-root-ca\n-----END CERTIFICATE-----");
});

test("worker rejects a stale delivery recipient that no longer matches the customer email", async () => {
  const db = makeClientHarness();
  db.Client.prototype.query = async function(sql, params = []) {
    db.calls.push({ kind: "query", sql, params });
    if (sql === "BEGIN" || sql === "COMMIT" || sql === "ROLLBACK") return { rows: [] };
    if (sql.includes("get_mailersend_delivery_recipient_for_egress")) {
      return { rows: [{
        recipient: "old@example.invalid",
        customer_id: "44444444-4444-4444-8444-444444444444",
        customer_email: "new@example.invalid",
      }] };
    }
    if (sql.includes("pg_advisory_lock") || sql.includes("pg_advisory_unlock")) return { rows: [{}] };
    throw new Error("unexpected SQL: " + sql);
  };
  let providerCalls = 0;
  const handler = createMailerSendEgressHandler({
    ClientImpl: db.Client, now: () => NOW,
    fetchImpl: async () => { providerCalls++; return new Response("unexpected"); },
  });
  const res = await handler(await makeRequest(legacyBody()), {
    DATABASE_URL: "postgresql://egress:pw@aws-0-example.pooler.supabase.com:5432/postgres",
    EGRESS_PROXY_SECRET: SECRET,
    RUNTIME_ENV: "test",
  });
  assert.equal(res.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal(db.calls.some(c => c.kind === "query" && c.sql.includes("pg_advisory_lock")), false);
});
