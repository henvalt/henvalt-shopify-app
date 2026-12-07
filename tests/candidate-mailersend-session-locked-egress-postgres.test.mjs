import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { Client } from "pg";
import { webcrypto } from "node:crypto";
import { createMailerSendEgressHandler } from "../cloudflare/mailersend-egress-worker.js";

globalThis.crypto ??= webcrypto;

const ADMIN_URL = process.env.DATABASE_URL;
const TENANT = "11111111-1111-4111-8111-111111111111";
const REQUEST = "22222222-2222-4222-8222-222222222222";
const ATTEMPT = "33333333-3333-4333-8333-333333333333";
const EMAIL = "customer@example.invalid";
const SECRET = "local-integration-secret";
const TOKEN = "synthetic-mailersend-provider-token-123";
const CLAIM = "b".repeat(64);
const EGRESS_URL = "https://api.mailersend.com/v1/email";
const DB_URL = ADMIN_URL.replace(/postgres(ql)?:\/\/[^@]+@/, "postgresql://henvalt_mailersend_egress:egress-test@");

let admin;

async function signRequest(body) {
  const raw = JSON.stringify(body);
  const timestamp = String(Math.floor(Date.now() / 1000));
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(timestamp + "." + raw));
  const signature = [...new Uint8Array(digest)].map(v => v.toString(16).padStart(2, "0")).join("");
  return new Request("https://worker.invalid/send", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-henvalt-egress-timestamp": timestamp,
      "x-henvalt-egress-signature": signature,
    },
    body: raw,
  });
}

function legacyBody() {
  return {
    mode: "legacy", tenant_id: TENANT, delivery_request_id: REQUEST,
    message: {
      from: { email: "recovery@example.invalid", name: "HENVALT" },
      to: [{ email: EMAIL }], subject: "Synthetic recovery", text: "Synthetic body",
    },
  };
}

function v2Body() {
  return {
    ...legacyBody(), mode: "v2", attempt_id: ATTEMPT, claim_token: CLAIM,
    fence_epoch: 1, provider_token: TOKEN, retry_job_id: null,
    retry_worker_id: null, generation_number: null,
  };
}

function worker(fetchImpl) {
  return createMailerSendEgressHandler({ fetchImpl, now: () => Date.now() });
}

function env() {
  return {
    DATABASE_URL: DB_URL,
    DATABASE_SSL: "disable",
    RUNTIME_ENV: "test",
    EGRESS_PROXY_SECRET: SECRET,
  };
}

function deferred() {
  let resolve;
  const promise = new Promise(r => { resolve = r; });
  return { promise, resolve };
}

function delay(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

before(async () => {
  assert.ok(ADMIN_URL, "DATABASE_URL must point to the PostgreSQL 17 test service");
  admin = new Client({ connectionString: ADMIN_URL });
  await admin.connect();
  await admin.query("DROP SCHEMA IF EXISTS henvalt_egress CASCADE");
  await admin.query("DROP SCHEMA IF EXISTS henvalt CASCADE");
  await admin.query("DROP SCHEMA IF EXISTS auth CASCADE");
  await admin.query("DROP ROLE IF EXISTS henvalt_mailersend_egress");
  await admin.query("CREATE ROLE henvalt_mailersend_egress LOGIN PASSWORD 'egress-test' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION");
  await admin.query("CREATE SCHEMA henvalt");
  await admin.query("CREATE SCHEMA henvalt_egress");
  await admin.query("CREATE SCHEMA auth");
  await admin.query(`
    CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE
    AS $auth$ SELECT nullif(current_setting('request.jwt.claim.role', true), '') $auth$;
  `);
  await admin.query(`
    CREATE TABLE henvalt.delivery_requests (
      id uuid PRIMARY KEY,
      tenant_id uuid NOT NULL,
      recipient_reference text NOT NULL
    );
    CREATE TABLE henvalt.email_suppressions (
      tenant_id uuid NOT NULL,
      email text NOT NULL,
      PRIMARY KEY (tenant_id, email)
    );
    INSERT INTO henvalt.delivery_requests(id, tenant_id, recipient_reference)
    VALUES ('${REQUEST}', '${TENANT}', '${EMAIL}');

    CREATE FUNCTION henvalt.lock_customer_communication_identity(p_tenant_id uuid, p_email text)
    RETURNS void LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $lock$
    BEGIN
      PERFORM pg_advisory_xact_lock(hashtextextended(
        'henvalt:customer-communication:' || p_tenant_id::text || ':' || lower(btrim(p_email)), 0
      ));
    END; $lock$;

    CREATE FUNCTION henvalt.get_mailersend_token_for_delivery(p_tenant_id uuid, p_delivery_request_id uuid)
    RETURNS text LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $token$
    DECLARE v_email text;
    BEGIN
      SELECT lower(btrim(recipient_reference)) INTO v_email
      FROM henvalt.delivery_requests WHERE id=p_delivery_request_id AND tenant_id=p_tenant_id;
      IF v_email IS NULL THEN RETURN NULL; END IF;
      PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_email);
      IF EXISTS (SELECT 1 FROM henvalt.email_suppressions WHERE tenant_id=p_tenant_id AND email=v_email) THEN
        RETURN NULL;
      END IF;
      RETURN '${TOKEN}';
    END; $token$;

    CREATE FUNCTION henvalt.begin_mailersend_delivery_egress_v2(
      p_tenant_id uuid, p_delivery_request_id uuid, p_attempt_id uuid, p_claim_token text,
      p_fence_epoch bigint, p_retry_job_id uuid, p_retry_worker_id text, p_generation_number integer
    ) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $begin$
    DECLARE v_email text;
    BEGIN
      IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED';
      END IF;
      SELECT lower(btrim(recipient_reference)) INTO v_email
      FROM henvalt.delivery_requests WHERE id=p_delivery_request_id AND tenant_id=p_tenant_id;
      IF v_email IS NULL THEN RETURN false; END IF;
      PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_email);
      RETURN NOT EXISTS (
        SELECT 1 FROM henvalt.email_suppressions WHERE tenant_id=p_tenant_id AND email=v_email
      );
    END; $begin$;
  `);

  await admin.query(`
    CREATE FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(
      p_tenant_id uuid, p_delivery_request_id uuid
    ) RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $identity$
    DECLARE v_email text;
    BEGIN
      IF session_user <> 'henvalt_mailersend_egress' THEN
        RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED';
      END IF;
      SELECT lower(btrim(recipient_reference)) INTO v_email
      FROM henvalt.delivery_requests WHERE id=p_delivery_request_id AND tenant_id=p_tenant_id;
      RETURN v_email;
    END; $identity$;

    CREATE FUNCTION henvalt_egress.get_mailersend_token_for_delivery(
      p_tenant_id uuid, p_delivery_request_id uuid
    ) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $legacy$
    BEGIN
      IF session_user <> 'henvalt_mailersend_egress' THEN
        RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED';
      END IF;
      RETURN henvalt.get_mailersend_token_for_delivery(p_tenant_id, p_delivery_request_id);
    END; $legacy$;

    CREATE FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(
      p_tenant_id uuid, p_delivery_request_id uuid, p_attempt_id uuid, p_claim_token text,
      p_fence_epoch bigint, p_retry_job_id uuid, p_retry_worker_id text, p_generation_number integer
    ) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $v2$
    BEGIN
      IF session_user <> 'henvalt_mailersend_egress' THEN
        RAISE EXCEPTION 'MAILERSEND_EGRESS_LOGIN_REQUIRED';
      END IF;
      PERFORM set_config('request.jwt.claim.role', 'service_role', true);
      RETURN henvalt.begin_mailersend_delivery_egress_v2(
        p_tenant_id, p_delivery_request_id, p_attempt_id, p_claim_token,
        p_fence_epoch, p_retry_job_id, p_retry_worker_id, p_generation_number
      );
    END; $v2$;
  `);

  await admin.query("REVOKE ALL ON FUNCTION henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer) FROM PUBLIC");
  await admin.query("GRANT USAGE ON SCHEMA henvalt_egress TO henvalt_mailersend_egress");
  await admin.query("GRANT EXECUTE ON FUNCTION henvalt_egress.get_mailersend_delivery_recipient_for_egress(uuid,uuid) TO henvalt_mailersend_egress");
  await admin.query("GRANT EXECUTE ON FUNCTION henvalt_egress.get_mailersend_token_for_delivery(uuid,uuid) TO henvalt_mailersend_egress");
  await admin.query("GRANT EXECUTE ON FUNCTION henvalt_egress.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer) TO henvalt_mailersend_egress");
});

after(async () => {
  if (admin) {
    await admin.query("DROP SCHEMA IF EXISTS henvalt_egress CASCADE");
    await admin.query("DROP SCHEMA IF EXISTS henvalt CASCADE");
    await admin.query("DROP SCHEMA IF EXISTS auth CASCADE");
    await admin.query("DROP ROLE IF EXISTS henvalt_mailersend_egress");
    await admin.end();
  }
});

test("real PostgreSQL session lock blocks suppression commit until MailerSend handoff returns", async () => {
  await admin.query("DELETE FROM henvalt.email_suppressions");
  const providerStarted = deferred();
  const releaseProvider = deferred();
  let providerCalls = 0;
  const handler = worker(async (url, init) => {
    providerCalls++;
    assert.equal(url, EGRESS_URL);
    assert.equal(init.headers.authorization, "Bearer " + TOKEN);
    providerStarted.resolve();
    await releaseProvider.promise;
    return new Response(JSON.stringify({ message: "accepted" }), { status: 202 });
  });

  const sendPromise = handler(await signRequest(legacyBody()), env());
  await providerStarted.promise;

  let revocationCommitted = false;
  const writer = new Client({ connectionString: ADMIN_URL });
  await writer.connect();
  const writerPromise = (async () => {
    await writer.query("BEGIN");
    await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid, $2::text)", [TENANT, EMAIL]);
    await writer.query("INSERT INTO henvalt.email_suppressions(tenant_id,email) VALUES ($1::uuid,$2::text)", [TENANT, EMAIL]);
    await writer.query("COMMIT");
    revocationCommitted = true;
    await writer.end();
  })();

  await delay(200);
  assert.equal(revocationCommitted, false, "revocation must remain blocked while provider handoff holds the session lock");
  releaseProvider.resolve();
  const sendResponse = await sendPromise;
  await writerPromise;

  assert.equal(sendResponse.status, 202);
  assert.equal(providerCalls, 1);
  assert.equal(revocationCommitted, true);
});

test("suppression committed first is observed by the legacy token RPC and produces zero provider calls", async () => {
  await admin.query("DELETE FROM henvalt.email_suppressions");
  const writer = new Client({ connectionString: ADMIN_URL });
  await writer.connect();
  await writer.query("BEGIN");
  await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid, $2::text)", [TENANT, EMAIL]);
  await writer.query("INSERT INTO henvalt.email_suppressions(tenant_id,email) VALUES ($1::uuid,$2::text)", [TENANT, EMAIL]);

  let providerCalls = 0;
  const started = deferred();
  const handler = worker(async () => { providerCalls++; started.resolve(); return new Response("unexpected", { status: 202 }); });
  const sendPromise = handler(await signRequest(legacyBody()), env());
  await delay(200);
  await writer.query("COMMIT");
  await writer.end();

  const result = await sendPromise;
  assert.equal(result.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal((await result.json()).stage, "pre_provider");
  assert.equal(await Promise.race([started.promise.then(() => true), delay(100).then(() => false)]), false);
});

test("suppression committed first also rejects the v2 final fence before provider HTTP", async () => {
  await admin.query("DELETE FROM henvalt.email_suppressions");
  const writer = new Client({ connectionString: ADMIN_URL });
  await writer.connect();
  await writer.query("BEGIN");
  await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid, $2::text)", [TENANT, EMAIL]);
  await writer.query("INSERT INTO henvalt.email_suppressions(tenant_id,email) VALUES ($1::uuid,$2::text)", [TENANT, EMAIL]);

  let providerCalls = 0;
  const handler = worker(async () => { providerCalls++; return new Response("unexpected", { status: 202 }); });
  const sendPromise = handler(await signRequest(v2Body()), env());
  await delay(200);
  await writer.query("COMMIT");
  await writer.end();

  const result = await sendPromise;
  assert.equal(result.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal((await result.json()).stage, "pre_provider");
});
