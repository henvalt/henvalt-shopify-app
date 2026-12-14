import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { runInNewContext } from 'node:vm';

const source = readFileSync(new URL('../supabase/functions/henvalt-merchant-dashboard/index.ts', import.meta.url), 'utf8');
const code = stripTypeScriptTypes(source.replace(/^import "jsr:[^"\n]+";\r?\n/, ''));
const A = { id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', shop_domain: 'fixture-a.myshopify.com' };
const B = { id: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', shop_domain: 'fixture-b.myshopify.com' };
const membership = [{ tenant_id: 'fixture-tenant' }];
const summaryFor = (conn) => ({ linked: true, shopName: conn.shop_domain, connectionId: conn.id,
  metrics: { revenueRecovered: 15 }, ledger: [{ id: 'fixture-ledger-' + conn.id }] });
const seriesFor = (conn) => ({ connectionId: conn.id, series: [{ recovered_revenue: 15 }], current_revenue: 15, previous_revenue: 0 });

async function request(options = {}) {
  const conn = options.conn ?? A;
  const calls = [];
  let membershipReads = 0, connectionReads = 0, handler;
  const env = { SUPABASE_URL: 'https://db.invalid', SUPABASE_SERVICE_ROLE_KEY: 'fixture-service', SUPABASE_ANON_KEY: 'fixture-anon' };
  runInNewContext(code, {
    Deno: { env: { get: (key) => env[key] }, serve: (fn) => { handler = fn; } },
    Request, Response, URL, Date, encodeURIComponent,
    fetch: async (url, init) => {
      const u = new URL(url);
      assert.equal(u.origin, env.SUPABASE_URL);
      calls.push({ path: u.pathname, init, search: u.searchParams });
      const path = u.pathname;
      if (path === '/auth/v1/user') return Response.json({ id: 'fixture-user' }, { status: options.authStatus ?? 200 });
      if (path === '/rest/v1/tenant_memberships') return Response.json(membershipReads++ ? (options.finalMembership ?? membership) : (options.initialMembership ?? membership));
      if (path === '/rest/v1/shopify_connections') return Response.json(connectionReads++ ? (options.finalConnections ?? [conn]) : (options.initialConnections ?? [conn]));
      if (path === '/rest/v1/rpc/control_plane_dashboard_summary') return Response.json(options.summary ?? summaryFor(conn));
      if (path === '/rest/v1/rpc/control_plane_revenue_series') return Response.json(options.series ?? seriesFor(conn));
      assert.fail('Unexpected outbound request: ' + path);
    },
  });
  const res = await handler(new Request('https://edge.invalid/report' + (options.query ?? '?from=2026-12-01&to=2026-12-13'), {
    headers: options.signedOut ? {} : { authorization: 'Bearer fixture-user' },
  }));
  return { status: res.status, body: await res.json(), cache: res.headers.get('cache-control'), calls };
}
const rpcCalls = (r) => r.calls.filter((c) => c.path.startsWith('/rest/v1/rpc/'));

for (const conn of [A, B]) test('returns only the resolved connection ' + conn.shop_domain, async () => {
  const r = await request({ conn });
  assert.equal(r.status, 200);
  assert.equal(r.body.connectionId, conn.id);
  assert.equal(r.body.shopName, conn.shop_domain);
  assert.deepEqual(r.body.ledger, summaryFor(conn).ledger);
  assert.equal(r.cache, 'no-store');
  assert.equal(rpcCalls(r).length, 2);
  for (const c of rpcCalls(r)) assert.equal(JSON.parse(c.init.body).p_shop_domain, conn.shop_domain);
  assert.equal(r.calls.filter((c) => c.path === '/rest/v1/shopify_connections').length, 2);
  assert.equal(r.calls.some((c) => c.path === '/rest/v1/revenue_ledger'), false);
});
for (const [label, options, status] of [
  ['same shop but wrong connection', { summary: { ...summaryFor(A), connectionId: B.id } }, 500],
  ['different shop', { summary: { ...summaryFor(A), shopName: B.shop_domain } }, 500],
  ['old RPC response without connection identity', { summary: { ...summaryFor(A), connectionId: null } }, 500],
  ['ledger response missing', { summary: { ...summaryFor(A), ledger: null } }, 500],
  ['different series connection', { series: seriesFor(B) }, 500],
  ['malformed series response', { series: { connectionId: A.id, series: null } }, 500],
  ['store switched during report', { finalConnections: [B] }, 409],
  ['store disconnected during report', { finalConnections: [] }, 409],
  ['multiple connections during report', { finalConnections: [A, B] }, 409],
  ['membership revoked during report', { finalMembership: [] }, 403],
  ['membership changed during report', { finalMembership: [{ tenant_id: 'other' }] }, 403],
  ['initially disconnected', { initialConnections: [] }, 409],
  ['initially ambiguous', { initialConnections: [A, B] }, 409],
  ['unlinked summary', { summary: { linked: false, ledger: [{ id: 'must-not-leak' }] } }, 409],
  ['signed out', { signedOut: true }, 401],
  ['expired token', { authStatus: 401 }, 401],
  ['invalid calendar date', { query: '?from=2026-02-30&to=2026-03-01' }, 400],
  ['reversed dates', { query: '?from=2026-12-13&to=2026-12-01' }, 400],
]) test(label + ' returns no merchant data', async () => {
  const r = await request(options);
  assert.equal(r.status, status);
  assert.equal(r.cache, 'no-store');
  assert.deepEqual(Object.keys(r.body), ['error']);
});
