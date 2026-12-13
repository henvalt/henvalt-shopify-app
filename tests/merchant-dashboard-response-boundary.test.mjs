import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { runInNewContext } from "node:vm";

const source = readFileSync(new URL("../supabase/functions/henvalt-merchant-dashboard/index.ts", import.meta.url), "utf8");
const code = stripTypeScriptTypes(source.replace(/^import "jsr:[^"\n]+";\r?\n/, ""));
const shop = "shop-a.myshopify.com";
const linked = { linked: true, shopName: shop, metrics: { revenueRecovered: 12.5 } };
const env = { SUPABASE_URL: "https://db.invalid", SUPABASE_SERVICE_ROLE_KEY: "fixture-service-key", SUPABASE_ANON_KEY: "fixture-anon-key" };

async function request({ query = "?from=2026-12-01&to=2026-12-13", summary = linked, token = "fixture-user", authStatus = 200, memberships = [{ tenant_id: "tenant-a" }], connections = [{ shop_domain: shop }] } = {}) {
  let handle;
  const calls = [];
  runInNewContext(code, {
    Deno: { env: { get: key => env[key] }, serve: fn => { handle = fn; } },
    Request, Response, URL, Date, encodeURIComponent,
    fetch: async (url, options) => {
      const u = new URL(url);
      assert.equal(u.origin, env.SUPABASE_URL, "no external requests are allowed");
      calls.push({ path: u.pathname, query: u.searchParams, options });
      if (u.pathname === "/auth/v1/user") return Response.json({ id: "user-a" }, { status: authStatus });
      if (u.pathname === "/rest/v1/tenant_memberships") return Response.json(memberships);
      if (u.pathname === "/rest/v1/shopify_connections") return Response.json(connections);
      if (u.pathname === "/rest/v1/rpc/control_plane_dashboard_summary") return Response.json(summary);
      assert.fail(`Unexpected fetch ${url}`);
    },
  });
  const response = await handle(new Request("https://dashboard.invalid/summary" + query, {
    headers: token ? { authorization: "Bearer " + token } : {},
  }));
  return { status: response.status, body: await response.json(), cache: response.headers.get("cache-control"), calls };
}
const reads = result => result.calls.filter(call => call.path.endsWith("/control_plane_dashboard_summary"));

test("valid matching shop is returned with exact UTC dates and no cache", async () => {
  const result = await request();
  assert.equal(result.status, 200);
  assert.equal(result.body.shopName, shop);
  assert.equal(result.body.metrics.revenueRecovered, 12.5);
  assert.equal(result.cache, "no-store");
  assert.deepEqual(JSON.parse(reads(result)[0].options.body), {
    p_shop_domain: shop, p_from: "2026-12-01T00:00:00.000Z", p_to: "2026-12-13T00:00:00.000Z",
  });
});
for (const [label, summary] of [
  ["different shop", { ...linked, shopName: "shop-b.myshopify.com" }],
  ["missing shop identity", { linked: true, metrics: linked.metrics }],
  ["empty shop identity", { ...linked, shopName: "" }],
]) {
  test(`linked summary with ${label} never exposes metrics`, async () => {
    const result = await request({ summary });
    assert.equal(result.status, 500);
    assert.deepEqual(result.body, { error: "dashboard_unavailable" });
    assert.equal(result.cache, "no-store");
  });
}
for (const query of [
  "?from=2026-02-30&to=2026-03-02", "?from=2026-12-01&to=2026-13-01",
  "?from=garbage", "?to=", "?from=0000-01-01&to=0000-01-02",
  "?from=2026-12-13&to=2026-12-01", "?from=2024-01-01&to=2026-12-13",
]) {
  test(`invalid supplied date range ${query} does not call reporting RPC`, async () => {
    const result = await request({ query });
    assert.equal(result.status, 400);
    assert.deepEqual(result.body, { error: "invalid_date_range" });
    assert.equal(reads(result).length, 0);
  });
}
test("valid leap date and omitted dates remain supported", async () => {
  assert.equal((await request({ query: "?from=2024-02-29&to=2024-02-29" })).status, 200);
  const result = await request({ query: "" });
  assert.equal(result.status, 200);
  assert.match(result.body.range.from, /^\d{4}-\d{2}-\d{2}$/);
});
for (const [label, options, status] of [
  ["signed out", { token: "" }, 401], ["invalid token", { authStatus: 401 }, 401],
  ["no membership", { memberships: [] }, 403], ["no active shop", { connections: [] }, 409],
  ["ambiguous shop", { connections: [{ shop_domain: shop }, { shop_domain: "shop-b.myshopify.com" }] }, 409],
]) {
  test(`${label} is denied before reporting RPC`, async () => {
    const result = await request(options);
    assert.equal(result.status, status);
    assert.equal(reads(result).length, 0);
  });
}
test("unlinked summary stays a 409 and returns no metrics", async () => {
  const result = await request({ summary: { linked: false, metrics: linked.metrics } });
  assert.equal(result.status, 409);
  assert.deepEqual(result.body, { error: "shop_not_connected" });
});
