import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync("supabase/functions/henvalt-merchant-dashboard/index.ts", "utf8");
const sql = readFileSync("supabase/migrations/202612140001_connection_scoped_dashboard_reporting.sql", "utf8");

test("v4 ledger and billing response comes from the connection-scoped RPC", () => {
  assert.doesNotMatch(source, /rest\("revenue_ledger\?/);
  assert.match(source, /ledger: summary\.ledger/);
  assert.match(source, /!Array\.isArray\(summary\.ledger\)/);
  assert.match(sql, /'billing',\(SELECT[\s\S]*?bm\.tenant_id=v_tenant\.id AND bm\.ledger_entry_id=rl\.id/);
  assert.match(sql, /'ledger', v_ledger/);
  assert.match(source, /revenueComparison:/);
});

test("candidate dashboard keeps the confirmed series and comparison fields", () => {
  assert.match(source, /p_granularity: granularity/);
  assert.match(source, /\["day", "week", "month"\]/);
  assert.match(source, /range: \{ from, to, granularity \}/);
  assert.match(source, /currentRevenue: revenue\?\.current_revenue/);
  assert.match(source, /previousRevenue: revenue\?\.previous_revenue/);
  assert.match(source, /changePercent: revenue\?\.change_percent/);
});

test("ledger is bounded, confirmed-only and connection-authorized", () => {
  assert.match(sql, /rl\.entry_type='RECOVERY' AND rl\.attribution_confidence='CONFIRMED' AND rl\.billable IS TRUE/);
  assert.match(sql, /rl\.created_at>=p_from AND rl\.created_at<p_to\+interval '1 day'/);
  assert.match(sql, /ORDER BY rl\.created_at DESC,rl\.id LIMIT 50/);
  assert.match(sql, /x\.shopify_connection_id=v_conn\.id AND x\.shopify_connection_id=henvalt\.reporting_ledger_connection/);
  assert.match(source, /summary\.connectionId !== connectionId/);
  assert.match(source, /revenue\?\.connectionId !== connectionId/);
  assert.match(source, /currentConnections\[0\]\.id !== connectionId/);
});
