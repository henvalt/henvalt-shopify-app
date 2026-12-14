import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
const context = { AbortController };
runInNewContext(readFileSync(new URL('../dashboard/report-scope.js', import.meta.url), 'utf8'), context);
const create = context.createHenvaltReportScope;
const A = { user: { id: 'owner-a' }, access_token: 'token-a' };
const B = { user: { id: 'owner-b' }, access_token: 'token-b' };

test('signed-out and malformed sessions cannot supply a bearer', () => {
  const s = create();
  assert.equal(s.begin().token, null);
  s.setSession({ access_token: 'unbound' });
  assert.equal(s.begin().token, null);
});
test('a new refresh aborts and supersedes every earlier request', () => {
  const s = create(); s.setSession(A);
  const old = s.begin(), next = s.begin();
  assert.equal(old.signal.aborted, true);
  assert.equal(s.current(old), false);
  assert.equal(s.current(next), true);
});
test('account switch aborts old requests and removes connection identity', () => {
  const s = create(); s.setSession(A);
  const old = s.begin(); assert.equal(s.bindConnection(old, 'store-a').accepted, true);
  s.setSession(B);
  const next = s.begin();
  assert.equal(old.signal.aborted, true);
  assert.equal(s.connectionId, null);
  assert.equal(s.bindConnection(old, 'store-a').accepted, false);
  assert.equal(s.bindConnection(next, 'store-b').accepted, true);
  assert.equal(s.connectionId, 'store-b');
});
test('sign-out fences pending results', () => {
  const s = create(); s.setSession(A);
  const old = s.begin(); s.bindConnection(old, 'store-a'); s.setSession(null);
  assert.equal(s.current(old), false);
  assert.equal(s.connectionId, null);
  assert.equal(s.begin().token, null);
});
test('same owner refreshed token invalidates old authorization', () => {
  const s = create(); s.setSession(A); const old = s.begin();
  s.setSession({ ...A, access_token: 'rotated' });
  assert.equal(old.signal.aborted, true);
  assert.equal(s.current(old), false);
  assert.equal(s.begin().token, 'rotated');
});
test('same session does not invalidate an in-flight request', () => {
  const s = create(); s.setSession(A); const r = s.begin();
  assert.equal(s.setSession({ ...A }), false);
  assert.equal(s.current(r), true);
});
test('active store changes are reported, not inherited', () => {
  const s = create(); s.setSession(A);
  let r = s.begin(); assert.equal(s.bindConnection(r, 'store-a').changed, true);
  r = s.begin(); assert.equal(s.bindConnection(r, 'store-a').changed, false);
  r = s.begin(); assert.equal(s.bindConnection(r, 'store-b').changed, true);
  assert.equal(s.connectionId, 'store-b');
});
test('a stale error cannot erase the newer store binding', () => {
  const s = create(); s.setSession(A); const old = s.begin(); const next = s.begin();
  s.bindConnection(next, 'store-b');
  assert.equal(s.forgetConnection(old), false);
  assert.equal(s.connectionId, 'store-b');
  assert.equal(s.forgetConnection(next), true);
  assert.equal(s.connectionId, null);
});
