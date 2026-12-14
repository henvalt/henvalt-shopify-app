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
  const env = { SUPABASE_URL: 'https://db.invalid', SUPABASE_SERVICE_ROLE_KEY: 'fixture-service', SUPABASE_ANON_KEY: 'fixture-anon', HENVALT_STAGE_NO_SEND: options.noSend ? 'true' : '' };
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
      if (path === '/rest/v1/rpc/merchant_performance_agreement' || path === '/rest/v1/rpc/accept_performance_agreement' || path === '/rest/v1/rpc/withdraw_performance_agreement') {
        assert.equal(init.headers.authorization, 'Bearer fixture-user');
        assert.equal(init.headers.apikey, 'fixture-anon');
        return Response.json(options.agreement ?? {connectionId:conn.id, accountStatus:'ACTIVE',canAccept:true,offer:null,accepted:null}, {status:options.agreementStatus??200});
      }
      if (path === '/rest/v1/rpc/merchant_recovery_controls' || path === '/rest/v1/rpc/set_merchant_recovery_enabled') {
        assert.equal(init.headers.authorization,'Bearer fixture-user');assert.equal(init.headers.apikey,'fixture-anon');
        return Response.json(options.recovery??{connectionId:conn.id,recoveryEnabled:false,canManage:true,canEnable:true,globalProviderEnabled:true,acceptedAgreementEligible:true,enabledFlowCount:1});
      }
      if (path === '/rest/v1/rpc/control_plane_dashboard_summary') return Response.json(options.summary ?? summaryFor(conn));
      if (path === '/rest/v1/rpc/control_plane_revenue_series') return Response.json(options.series ?? seriesFor(conn));
      assert.fail('Unexpected outbound request: ' + path);
    },
  });
  const res = await handler(new Request('https://edge.invalid/report' + (options.query ?? '?from=2026-12-01&to=2026-12-13'), {
    method: options.method ?? 'GET',
    headers: options.signedOut ? {} : { authorization: 'Bearer fixture-user' },
    ...(options.body ? {body:JSON.stringify(options.body)} : {}),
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

const agreementQuery = '?view=performance-agreement&connectionId='+A.id;
const acceptBody = {agreementId:'cccccccc-cccc-4ccc-8ccc-cccccccccccc',version:'fixture-v1',termsSha256:'a'.repeat(64),confirmed:true,percentage:99};
test('agreement read uses actor JWT and exact verified connection',async()=>{
 const r=await request({query:agreementQuery});
 assert.equal(r.status,200);assert.equal(r.body.connectionId,A.id);
 assert.equal(rpcCalls(r).length,1);assert.deepEqual(JSON.parse(rpcCalls(r)[0].init.body),{p_connection_id:A.id});
});
test('agreement acceptance passes only explicit version and digest, not client rate',async()=>{
 const r=await request({query:agreementQuery,method:'POST',body:acceptBody});
 assert.equal(r.status,200);assert.equal(rpcCalls(r)[0].path,'/rest/v1/rpc/accept_performance_agreement');
 assert.deepEqual(JSON.parse(rpcCalls(r)[0].init.body),{p_connection_id:A.id,p_agreement_id:acceptBody.agreementId,p_version:acceptBody.version,p_terms_sha256:acceptBody.termsSha256});
});
for(const [label,options,status] of [
 ['wrong connection',{query:'?view=performance-agreement&connectionId='+B.id},409],
 ['unconfirmed acceptance',{method:'POST',body:{...acceptBody,confirmed:false}},400],
 ['owner denied',{method:'POST',body:acceptBody,agreementStatus:403},403],
 ['response scope mismatch',{agreement:{connectionId:B.id}},409],
 ['connection switched',{finalConnections:[B]},409],
 ['membership revoked',{finalMembership:[]},403]
])test('agreement '+label+' fails closed',async()=>{
 const r=await request({query:agreementQuery,...options});assert.equal(r.status,status);assert.deepEqual(Object.keys(r.body),['error']);
});

test('withdrawal uses the authenticated actor and exact accepted version',async()=>{const r=await request({query:agreementQuery,method:'POST',body:{...acceptBody,action:'withdraw'}});assert.equal(r.status,200);assert.equal(rpcCalls(r)[0].path,'/rest/v1/rpc/withdraw_performance_agreement');assert.deepEqual(JSON.parse(rpcCalls(r)[0].init.body),{p_connection_id:A.id,p_agreement_id:acceptBody.agreementId,p_version:acceptBody.version,p_terms_sha256:acceptBody.termsSha256});});
test('unknown agreement action is denied before RPC',async()=>{const r=await request({query:agreementQuery,method:'POST',body:{...acceptBody,action:'replace'}});assert.equal(r.status,400);assert.equal(rpcCalls(r).length,0);});

const recoveryQuery='?view=recovery-controls&connectionId='+A.id;
test('emergency stop calls authenticated scoped settings RPC',async()=>{const r=await request({query:recoveryQuery,method:'POST',body:{enabled:false,confirmed:true}});assert.equal(r.status,200);assert.equal(rpcCalls(r)[0].path,'/rest/v1/rpc/set_merchant_recovery_enabled');assert.deepEqual(JSON.parse(rpcCalls(r)[0].init.body),{p_connection_id:A.id,p_enabled:false});});
test('recovery read uses scoped JWT',async()=>{const r=await request({query:recoveryQuery});assert.equal(r.status,200);assert.equal(rpcCalls(r)[0].path,'/rest/v1/rpc/merchant_recovery_controls');});
for(const [name,options,status] of [['unconfirmed',{method:'POST',body:{enabled:true,confirmed:false}},400],['no-send stage',{method:'POST',body:{enabled:true,confirmed:true},noSend:true},403],['foreign store',{query:'?view=recovery-controls&connectionId='+B.id},409],['stale response',{recovery:{connectionId:B.id}},409]])test('recovery '+name+' denies',async()=>{const r=await request({query:recoveryQuery,...options});assert.equal(r.status,status);assert.deepEqual(Object.keys(r.body),['error']);});
