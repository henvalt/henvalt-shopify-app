import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createStrictDeliveryHandler, isSecureSessionPoolerUrl } from '../supabase/functions/henvalt-mailersend-delivery/strict-handler.mjs';

const tenantId = '00000000-0000-4000-8000-000000000001';
const requestId = '00000000-0000-4000-8000-000000000002';
const recipient = 'race@example.test';
test('Session Pooler URL requires port 5432 and explicit TLS enforcement', () => {
  const valid = 'postgresql://postgres.project:secret@aws-0-ap-southeast-2.pooler.supabase.com:5432/postgres?sslmode=require';
  assert.equal(isSecureSessionPoolerUrl(valid), true);
  assert.equal(isSecureSessionPoolerUrl(valid.replace('sslmode=require','sslmode=prefer')), false);
  assert.equal(isSecureSessionPoolerUrl(valid.replace('?sslmode=require','')), false);
  assert.equal(isSecureSessionPoolerUrl(valid.replace(':5432/',':6543/')), false);
  assert.equal(isSecureSessionPoolerUrl(valid.replace('aws-0-ap-southeast-2.pooler.supabase.com','db.project.supabase.co')), false);
  assert.equal(isSecureSessionPoolerUrl('not-a-url'), false);
});

const payload = {
  tenant_id: tenantId,
  delivery_request_id: requestId,
  to: recipient,
  from_email: 'recovery@example.test',
  from_name: 'HENVALT',
  subject: 'Recovery test',
  html_body: '<p>Synthetic body</p>',
  text_body: 'Synthetic body',
};

function createDb({ token = 'x'.repeat(40), sender = payload.from_email } = {}) {
  const events = [];
  let sessionAlive = true;
  let heldLocks = 0;
  const db = {
    async queryObject(query, args = []) {
      if (!sessionAlive) throw new Error('synthetic PostgreSQL session lost');
      const normalized = query.replace(/\s+/g, ' ').trim();
      events.push({ kind: 'sql', query: normalized, args });
      if (normalized.includes('recipient_reference')) {
        return { rows: [{ recipient }] };
      }
      if (normalized.includes('sending_identities')) {
        return { rows: sender ? [{ sender_reference: sender }] : [] };
      }
      if (normalized.includes('pg_advisory_lock_shared(') || normalized.includes('pg_advisory_lock(')) {
        heldLocks++;
        return { rows: [{ locked: null }] };
      }
      if (normalized.includes('pg_advisory_unlock_shared(') || normalized.includes('pg_advisory_unlock(')) {
        heldLocks = Math.max(0, heldLocks - 1);
        return { rows: [{ unlocked: true }] };
      }
      if (normalized === 'BEGIN' || normalized === 'COMMIT' || normalized === 'ROLLBACK') {
        return { rows: [] };
      }
      if (normalized.includes('assert_mailersend_delivery_envelope')) {
        return { rows: [{ allowed: true }] };
      }
      if (normalized.includes('get_mailersend_token_for_delivery')) {
        return { rows: [{ provider_token: token }] };
      }
      return { rows: [] };
    },
    async release() { heldLocks = 0; events.push({ kind: 'release' }); },
  };
  return {
    db,
    events,
    dropSession() {
      sessionAlive = false;
      heldLocks = 0;
      events.push({ kind: 'session-lost' });
    },
    getHeldLocks() { return heldLocks; },
  };
}

const request = (body = payload) => new Request('https://edge.test/deliver', {
  method: 'POST',
  headers: { authorization: 'Bearer service-secret', 'content-type': 'application/json' },
  body: JSON.stringify(body),
});

test('holds the session advisory lock across committed claim and provider HTTP handoff', async () => {
  const { db, events } = createDb();
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async (_url, init) => {
      providerCalls++;
      assert.equal(init.method, 'POST');
      assert.ok(init.signal);
      events.push({ kind: 'provider' });
      return new Response(JSON.stringify({ message: 'accepted' }), {
        status: 202,
        headers: { 'x-message-id': 'msg-test-1' },
      });
    },
  });

  const response = await handler(request());
  assert.equal(response.status, 202);
  assert.equal(response.headers.get('x-message-id'), 'msg-test-1');
  assert.deepEqual(await response.json(), { message: 'accepted' });
  assert.equal(providerCalls, 1);
  const kinds = events.map((event) => event.kind === 'sql'
    ? (event.query.includes('mailer-send-global-eligibility') && event.query.startsWith('SELECT pg_advisory_lock_shared') ? 'policy-lock'
      : event.query.includes('mailer-send-tenant:') && event.query.startsWith('SELECT pg_advisory_lock_shared') ? 'tenant-lock'
      : event.query.startsWith('SELECT pg_advisory_lock') ? 'recipient-lock'
      : event.query.includes('mailer-send-global-eligibility') && event.query.startsWith('SELECT pg_advisory_unlock_shared') ? 'policy-unlock'
      : event.query.includes('mailer-send-tenant:') && event.query.startsWith('SELECT pg_advisory_unlock_shared') ? 'tenant-unlock'
      : event.query.startsWith('SELECT pg_advisory_unlock') ? 'recipient-unlock'
      : event.query)
    : event.kind);
  assert.ok(kinds.indexOf('policy-lock') < kinds.indexOf('tenant-lock'));
  assert.ok(kinds.indexOf('tenant-lock') < kinds.indexOf('recipient-lock'));
  assert.ok(kinds.indexOf('recipient-lock') < kinds.indexOf('BEGIN'));
  assert.ok(kinds.indexOf('COMMIT') < kinds.indexOf('provider'));
  assert.ok(kinds.indexOf('provider') < kinds.indexOf('recipient-unlock'));
  assert.ok(kinds.indexOf('recipient-unlock') < kinds.indexOf('tenant-unlock'));
  assert.ok(kinds.indexOf('tenant-unlock') < kinds.indexOf('policy-unlock'));
  assert.equal(kinds.at(-1), 'release');
});

test('database envelope assertion validates caller message fields before releasing the token', async () => {
  const { db, events } = createDb();
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async (_url, init) => {
      providerCalls++;
      const message = JSON.parse(init.body);
      assert.equal(message.subject, payload.subject);
      assert.equal(message.html, payload.html_body);
      assert.equal(message.text, payload.text_body);
      return new Response('{}', { status: 202 });
    },
  });

  const response = await handler(request());
  assert.equal(response.status, 202);
  const assertionIndex = events.findIndex((event) => event.kind === 'sql' && event.query.includes('assert_mailersend_delivery_envelope'));
  const tokenIndex = events.findIndex((event) => event.kind === 'sql' && event.query.includes('get_mailersend_token_for_delivery'));
  const providerIndex = events.findIndex((event) => event.kind === 'provider');
  assert.ok(assertionIndex >= 0 && tokenIndex > assertionIndex);
  assert.equal(providerCalls, 1);
});

test('denies a caller-controlled subject or body before token release and provider egress', async () => {
  for (const field of ['subject', 'html_body', 'text_body', 'from_name', 'reply_to']) {
    const { db, events } = createDb();
    const originalQueryObject = db.queryObject.bind(db);
    db.queryObject = async (query, args = []) => {
      if (query.includes('assert_mailersend_delivery_envelope')) {
        events.push({ kind: 'sql', query: query.replace(/\\s+/g, ' ').trim(), args });
        return { rows: [{ allowed: false }] };
      }
      return originalQueryObject(query, args);
    };
    let providerCalls = 0;
    const handler = createStrictDeliveryHandler({
      serviceRoleKey: 'service-secret',
      acquireDbSession: async () => db,
      fetchImpl: async () => { providerCalls++; return new Response('{}', { status: 202 }); },
    });
    const response = await handler(request({ ...payload, [field]: field === 'reply_to' ? 'attacker@example.test' : 'attacker-controlled-value' }));
    assert.equal(response.status, 409, field);
    assert.equal((await response.json()).error, 'delivery_envelope_not_authorized');
    assert.equal(providerCalls, 0, field);
    const assertionIndex = events.findIndex((event) => event.kind === 'sql' && event.query.includes('assert_mailersend_delivery_envelope'));
    const tokenIndex = events.findIndex((event) => event.kind === 'sql' && event.query.includes('get_mailersend_token_for_delivery'));
    assert.ok(assertionIndex >= 0, field);
    assert.equal(tokenIndex, -1, field);
  }
});

test('rejects a payload sender that differs from the active tenant identity before token claim', async () => {
  const { db, events } = createDb({ sender: 'other@example.test' });
  let providerCalls = 0;
  let tokenCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => { providerCalls++; return new Response('{}', { status: 202 }); },
  });
  const response = await handler(request());
  const body = await response.json();
  tokenCalls = events.filter((event) => event.kind === 'sql' && event.query.includes('get_mailersend_token_for_delivery')).length;
  assert.equal(response.status, 409);
  assert.equal(body.error, 'delivery_sender_mismatch');
  assert.equal(providerCalls, 0);
  assert.equal(tokenCalls, 0);
  assert.ok(events.some((event) => event.kind === 'sql' && event.query.includes('ROLLBACK')));
  assert.ok(events.some((event) => event.kind === 'release'));
});

test('rejects recipient mismatch before acquiring a lock or calling MailerSend', async () => {
  const { db, events } = createDb();
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => { providerCalls++; return new Response('{}', { status: 202 }); },
  });

  const response = await handler(request({ ...payload, to: 'attacker@example.test' }));
  assert.equal(response.status, 409);
  assert.equal(providerCalls, 0);
  assert.equal(events.some((event) => event.kind === 'sql' && event.query.includes('pg_advisory_lock(')), false);
  assert.equal(events.some((event) => event.kind === 'sql' && event.query.includes('pg_advisory_lock_shared(')), false);
});

test('does not call provider when the production token RPC rejects or returns no credential', async () => {
  const { db, events } = createDb({ token: null });
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => { providerCalls++; return new Response('{}', { status: 202 }); },
  });

  const response = await handler(request());
  assert.equal(response.status, 409);
  assert.equal(providerCalls, 0);
  assert.ok(events.some((event) => event.kind === 'sql' && event.query === 'ROLLBACK'));
  assert.ok(events.some((event) => event.kind === 'sql' && event.query.includes('pg_advisory_unlock(')));
  assert.equal(events.filter((event) => event.kind === 'sql' && event.query.includes('pg_advisory_unlock_shared(')).length, 2);
});

test('transport ambiguity never retries and releases the lock after the durable claim commit', async () => {
  const { db, events } = createDb();
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => { providerCalls++; throw new Error('synthetic network reset'); },
  });

  const response = await handler(request());
  const body = await response.json();
  assert.equal(response.status, 502);
  assert.equal(body.error, 'provider_transport_ambiguous');
  assert.equal(providerCalls, 1);
  const commitIndex = events.findIndex((event) => event.kind === 'sql' && event.query === 'COMMIT');
  const unlockIndex = events.findIndex((event) => event.kind === 'sql' && event.query.includes('pg_advisory_unlock('));
  assert.ok(commitIndex >= 0 && unlockIndex > commitIndex);
});

test('implementation uses global, tenant and recipient locks plus a session-pooler connection', () => {
  const handler = readFileSync(
    new URL('../supabase/functions/henvalt-mailersend-delivery/strict-handler.mjs', import.meta.url),
    'utf8',
  );
  const entry = readFileSync(
    new URL('../supabase/functions/henvalt-mailersend-delivery/index.ts', import.meta.url),
    'utf8',
  );
  assert.ok(handler.includes('henvalt:customer-communication:'));
  assert.ok(handler.includes('henvalt:mailer-send-tenant:'));
  assert.ok(handler.includes('henvalt:mailer-send-global-eligibility'));
  assert.ok(handler.includes('pg_advisory_lock_shared('));
  assert.ok(handler.includes('pg_advisory_unlock_shared('));
  assert.ok(handler.includes('pg_advisory_lock('));
  assert.ok(handler.includes('pg_advisory_unlock('));
  assert.ok(handler.includes('AbortSignal.timeout(providerTimeoutMs)'));
  assert.ok(handler.includes('get_mailersend_token_for_delivery'));
  assert.ok(handler.includes('henvalt.sending_identities'));
  assert.ok(handler.includes('si.sender_reference'));
  assert.ok(entry.includes('HENVALT_EGRESS_DB_URL'));
  assert.ok(handler.includes('.pooler.supabase.com'));
  assert.ok(handler.includes('parsed.port === "5432"'));
  assert.ok(handler.includes('parsed.searchParams.get("sslmode") === "require"'));
  assert.equal(entry.includes('Deno.env.get("SUPABASE_DB_URL")'), false);
  assert.ok(entry.includes('new Client(DATABASE_URL)'));
  assert.ok(entry.includes('client.end()'));
  assert.ok(entry.includes('failure cannot return a lock-bearing session to a reusable pool'));
  assert.ok(entry.includes('jsr:@db/postgres@0.19.5'));
});


test('provider HTTP 5xx preserves the v1 response contract after exactly one committed claim', async () => {
  const { db, events } = createDb();
  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => {
      providerCalls++;
      events.push({ kind: 'provider-5xx' });
      return new Response(JSON.stringify({ message: 'synthetic provider unavailable' }), {
        status: 503,
        headers: { 'content-type': 'application/json', 'x-message-id': 'msg-ambiguous-503' },
      });
    },
  });

  const response = await handler(request());
  assert.equal(response.status, 503);
  assert.equal(response.headers.get('x-message-id'), 'msg-ambiguous-503');
  assert.deepEqual(await response.json(), { message: 'synthetic provider unavailable' });
  assert.equal(providerCalls, 1);
  const commitIndex = events.findIndex((event) => event.kind === 'sql' && event.query === 'COMMIT');
  const providerIndex = events.findIndex((event) => event.kind === 'provider-5xx');
  assert.ok(commitIndex >= 0 && providerIndex > commitIndex);
});

test('a second invocation for the same claimed request cannot make a second provider call', async () => {
  const { db } = createDb();
  let claimCount = 0;
  const originalQueryObject = db.queryObject.bind(db);
  db.queryObject = async (query, args = []) => {
    if (query.includes('get_mailersend_token_for_delivery')) {
      claimCount++;
      if (claimCount > 1) {
        throw new Error('DELIVERY_PROVIDER_ATTEMPT_ALREADY_CLAIMED_OR_UNAUTHORIZED');
      }
    }
    return originalQueryObject(query, args);
  };

  let providerCalls = 0;
  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => {
      providerCalls++;
      return new Response(JSON.stringify({ message: 'synthetic ambiguous 503' }), { status: 503 });
    },
  });

  const first = await handler(request());
  assert.equal(first.status, 503);
  const second = await handler(request());
  assert.equal(second.status, 503);
  assert.equal((await second.json()).error, 'delivery_egress_failed_closed');
  assert.equal(claimCount, 2);
  assert.equal(providerCalls, 1);
});


test('fault injection: lost PostgreSQL session drops advisory locks while provider fetch is still pending', async () => {
  const { db, events, dropSession, getHeldLocks } = createDb();
  let providerCalls = 0;
  let providerStarted;
  let resolveProvider;
  const started = new Promise((resolve) => { providerStarted = resolve; });
  const providerResponse = new Promise((resolve) => { resolveProvider = resolve; });

  const handler = createStrictDeliveryHandler({
    serviceRoleKey: 'service-secret',
    acquireDbSession: async () => db,
    fetchImpl: async () => {
      providerCalls++;
      providerStarted();
      return providerResponse;
    },
  });

  const responsePromise = handler(request());
  await started;
  assert.equal(providerCalls, 1);
  assert.equal(getHeldLocks(), 3, 'policy, tenant and recipient locks are held during provider handoff');
  assert.ok(events.some((event) => event.kind === 'sql' && event.query === 'COMMIT'));

  // Model PostgreSQL's server-side behavior on an unexpected session disconnect:
  // session-level advisory locks are released immediately, independent of the
  // still-pending provider HTTP promise. This is fault injection, not a real
  // PostgreSQL/Session Pooler integration test.
  dropSession();
  assert.equal(getHeldLocks(), 0);
  assert.ok(events.some((event) => event.kind === 'session-lost'));

  // The provider request is deliberately still pending at the point locks vanish.
  resolveProvider(new Response(JSON.stringify({ message: 'accepted after DB session loss' }), { status: 202 }));
  const response = await responsePromise;
  assert.equal(response.status, 202);
  assert.equal(providerCalls, 1);
  assert.equal(getHeldLocks(), 0);
});
