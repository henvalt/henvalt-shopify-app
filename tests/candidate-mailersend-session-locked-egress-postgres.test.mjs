import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { Client } from "pg";
import { readFileSync } from "node:fs";
import { webcrypto } from "node:crypto";
import { createMailerSendEgressHandler } from "../cloudflare/mailersend-egress-worker.js";

globalThis.crypto ??= webcrypto;

const ADMIN_URL = process.env.DATABASE_URL;
const TENANT = "11111111-1111-4111-8111-111111111111";
const REQUEST = "22222222-2222-4222-8222-222222222222";
const ATTEMPT = "33333333-3333-4333-8333-333333333333";
const CUSTOMER = "44444444-4444-4444-8444-444444444444";
const OPPORTUNITY = "55555555-5555-4555-8555-555555555555";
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
  await admin.query("CREATE ROLE anon NOLOGIN");
  await admin.query("CREATE ROLE authenticated NOLOGIN");
  await admin.query("CREATE ROLE service_role NOLOGIN");
  await admin.query("CREATE SCHEMA henvalt");
  await admin.query("CREATE SCHEMA auth");
  await admin.query(`
    CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE
    AS $auth$ SELECT nullif(current_setting('request.jwt.claim.role', true), '') $auth$;
  `);
  await admin.query(`
    CREATE TABLE henvalt.customers (
      id uuid PRIMARY KEY,
      tenant_id uuid NOT NULL,
      email text NOT NULL,
      email_consent boolean NOT NULL DEFAULT true
    );
    CREATE TABLE henvalt.opportunities (
      id uuid PRIMARY KEY,
      tenant_id uuid NOT NULL,
      customer_id uuid NOT NULL REFERENCES henvalt.customers(id)
    );
    CREATE TABLE henvalt.delivery_requests (
      id uuid PRIMARY KEY,
      tenant_id uuid NOT NULL,
      opportunity_id uuid NOT NULL REFERENCES henvalt.opportunities(id),
      recipient_reference text NOT NULL
    );
    CREATE TABLE henvalt.email_suppressions (
      tenant_id uuid NOT NULL,
      email text NOT NULL,
      PRIMARY KEY (tenant_id, email)
    );
    INSERT INTO henvalt.customers(id, tenant_id, email, email_consent)
    VALUES ('${CUSTOMER}', '${TENANT}', '${EMAIL}', true);
    INSERT INTO henvalt.opportunities(id, tenant_id, customer_id)
    VALUES ('${OPPORTUNITY}', '${TENANT}', '${CUSTOMER}');
    INSERT INTO henvalt.delivery_requests(id, tenant_id, opportunity_id, recipient_reference)
    VALUES ('${REQUEST}', '${TENANT}', '${OPPORTUNITY}', '${EMAIL}');

    CREATE FUNCTION henvalt.lock_customer_communication_customer(p_tenant_id uuid, p_customer_id uuid)
    RETURNS void LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $customer_lock$
    BEGIN
      PERFORM pg_advisory_xact_lock(hashtextextended(
        'henvalt:customer-communication-customer:' || p_tenant_id::text || ':' || p_customer_id::text, 0
      ));
    END; $customer_lock$;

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
    DECLARE v_email text; v_customer_id uuid;
    BEGIN
      SELECT lower(btrim(dr.recipient_reference)), c.id
        INTO v_email, v_customer_id
        FROM henvalt.delivery_requests dr
        JOIN henvalt.opportunities o ON o.id=dr.opportunity_id AND o.tenant_id=dr.tenant_id
        JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id
       WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id
         AND lower(btrim(c.email))=lower(btrim(dr.recipient_reference));
      IF v_email IS NULL OR v_customer_id IS NULL THEN RETURN NULL; END IF;
      PERFORM henvalt.lock_customer_communication_customer(p_tenant_id, v_customer_id);
      PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_email);
      IF EXISTS (SELECT 1 FROM henvalt.email_suppressions WHERE tenant_id=p_tenant_id AND email=v_email)
         OR NOT EXISTS (SELECT 1 FROM henvalt.customers WHERE id=v_customer_id AND tenant_id=p_tenant_id AND email_consent=true) THEN
        RETURN NULL;
      END IF;
      RETURN '${TOKEN}';
    END; $token$;

    CREATE FUNCTION henvalt.mark_mailersend_provider_egress_started(
      p_tenant_id uuid, p_delivery_request_id uuid
    ) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $mark$
    BEGIN
      IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED';
      END IF;
      RETURN true;
    END; $mark$;

    CREATE FUNCTION henvalt.begin_mailersend_delivery_egress_v2(
      p_tenant_id uuid, p_delivery_request_id uuid, p_attempt_id uuid, p_claim_token text,
      p_fence_epoch bigint, p_retry_job_id uuid, p_retry_worker_id text, p_generation_number integer
    ) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = pg_catalog, henvalt, pg_temp AS $begin$
    DECLARE v_email text; v_customer_id uuid;
    BEGIN
      IF auth.role() IS DISTINCT FROM 'service_role' THEN
        RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED';
      END IF;
      SELECT lower(btrim(dr.recipient_reference)), c.id
        INTO v_email, v_customer_id
        FROM henvalt.delivery_requests dr
        JOIN henvalt.opportunities o ON o.id=dr.opportunity_id AND o.tenant_id=dr.tenant_id
        JOIN henvalt.customers c ON c.id=o.customer_id AND c.tenant_id=o.tenant_id
       WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id
         AND lower(btrim(c.email))=lower(btrim(dr.recipient_reference));
      IF v_email IS NULL OR v_customer_id IS NULL THEN RETURN false; END IF;
      PERFORM henvalt.lock_customer_communication_customer(p_tenant_id, v_customer_id);
      PERFORM henvalt.lock_customer_communication_identity(p_tenant_id, v_email);
      IF EXISTS (
        SELECT 1 FROM henvalt.email_suppressions WHERE tenant_id=p_tenant_id AND email=v_email
      ) OR NOT EXISTS (
        SELECT 1 FROM henvalt.customers WHERE id=v_customer_id AND tenant_id=p_tenant_id AND email_consent=true
      ) THEN
        RETURN false;
      END IF;
      RETURN henvalt.mark_mailersend_provider_egress_started(p_tenant_id, p_delivery_request_id);
    END; $begin$;
  `);

  // Execute the actual candidate migration, not a hand-copied approximation.
  const migrationSql = readFileSync(
    new URL("../supabase/migrations/20261207160000_mailersend_session_locked_egress_role.sql", import.meta.url),
    "utf8",
  );
  await admin.query(migrationSql);
  await admin.query("ALTER ROLE henvalt_mailersend_egress PASSWORD 'egress-test'");
  const acl = await admin.query(`
    SELECT
      has_schema_privilege('henvalt_mailersend_egress', 'henvalt', 'USAGE') AS app_schema_usage,
      has_table_privilege('henvalt_mailersend_egress', 'henvalt.delivery_requests', 'SELECT') AS request_table_select,
      has_function_privilege('henvalt_mailersend_egress', 'henvalt.get_mailersend_token_for_delivery(uuid,uuid)', 'EXECUTE') AS direct_legacy_rpc,
      has_function_privilege('henvalt_mailersend_egress', 'henvalt.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)', 'EXECUTE') AS direct_v2_rpc,
      has_function_privilege('henvalt_mailersend_egress', 'henvalt_egress.get_mailersend_delivery_recipient_for_egress(uuid,uuid)', 'EXECUTE') AS wrapped_identity_rpc,
      has_function_privilege('henvalt_mailersend_egress', 'henvalt_egress.begin_mailersend_delivery_egress_v2(uuid,uuid,uuid,text,bigint,uuid,text,integer)', 'EXECUTE') AS wrapped_v2_rpc
  `);
  assert.equal(acl.rows[0].app_schema_usage, false);
  assert.equal(acl.rows[0].request_table_select, false);
  assert.equal(acl.rows[0].direct_legacy_rpc, false);
  assert.equal(acl.rows[0].direct_v2_rpc, false);
  assert.equal(acl.rows[0].wrapped_identity_rpc, true);
  assert.equal(acl.rows[0].wrapped_v2_rpc, true);
});

after(async () => {
  if (admin) {
    await admin.query("DROP SCHEMA IF EXISTS henvalt_egress CASCADE");
    await admin.query("DROP SCHEMA IF EXISTS henvalt CASCADE");
    await admin.query("DROP SCHEMA IF EXISTS auth CASCADE");
    await admin.query("DROP ROLE IF EXISTS henvalt_mailersend_egress");
    await admin.query("DROP ROLE IF EXISTS anon");
    await admin.query("DROP ROLE IF EXISTS authenticated");
    await admin.query("DROP ROLE IF EXISTS service_role");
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

test("customer email change committed first blocks a stale delivery before provider HTTP", async () => {
  await admin.query("DELETE FROM henvalt.email_suppressions");
  await admin.query("UPDATE henvalt.customers SET email=$1, email_consent=true WHERE id=$2::uuid", [EMAIL, CUSTOMER]);

  const writer = new Client({ connectionString: ADMIN_URL });
  await writer.connect();
  await writer.query("BEGIN");
  await writer.query("SELECT henvalt.lock_customer_communication_customer($1::uuid,$2::uuid)", [TENANT, CUSTOMER]);
  await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid,$2::text)", [TENANT, EMAIL]);
  await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid,$2::text)", [TENANT, "new-address@example.invalid"]);
  await writer.query("UPDATE henvalt.customers SET email='new-address@example.invalid' WHERE id=$1::uuid", [CUSTOMER]);

  let providerCalls = 0;
  const handler = worker(async () => { providerCalls++; return new Response("unexpected", { status: 202 }); });
  const sendPromise = handler(await signRequest(legacyBody()), env());
  await delay(200);
  await writer.query("COMMIT");
  await writer.end();

  const result = await sendPromise;
  assert.equal(result.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal((await result.json()).error, "delivery_recipient_changed_before_egress");
});

test("customer consent revocation committed first is observed before provider HTTP", async () => {
  await admin.query("DELETE FROM henvalt.email_suppressions");
  await admin.query("UPDATE henvalt.customers SET email=$1, email_consent=true WHERE id=$2::uuid", [EMAIL, CUSTOMER]);

  const writer = new Client({ connectionString: ADMIN_URL });
  await writer.connect();
  await writer.query("BEGIN");
  await writer.query("SELECT henvalt.lock_customer_communication_customer($1::uuid,$2::uuid)", [TENANT, CUSTOMER]);
  await writer.query("SELECT henvalt.lock_customer_communication_identity($1::uuid,$2::text)", [TENANT, EMAIL]);
  await writer.query("UPDATE henvalt.customers SET email_consent=false WHERE id=$1::uuid", [CUSTOMER]);
  await writer.query("INSERT INTO henvalt.email_suppressions(tenant_id,email) VALUES ($1::uuid,$2::text)", [TENANT, EMAIL]);

  let providerCalls = 0;
  const handler = worker(async () => { providerCalls++; return new Response("unexpected", { status: 202 }); });
  const sendPromise = handler(await signRequest(legacyBody()), env());
  await delay(200);
  await writer.query("COMMIT");
  await writer.end();

  const result = await sendPromise;
  assert.equal(result.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal((await result.json()).error, "tenant_provider_credential_unavailable");
});
