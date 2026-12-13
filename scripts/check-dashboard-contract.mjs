import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const html = await readFile(new URL("../dashboard/index.html", import.meta.url), "utf8");
const api = await readFile(
  new URL("../supabase/functions/henvalt-merchant-dashboard/index.ts", import.meta.url),
  "utf8",
);
const oauth = await readFile(
  new URL("../supabase/functions/henvalt-shopify-oauth/index.ts", import.meta.url),
  "utf8",
);
const shopifyConfig = await readFile(new URL("../shopify.app.toml", import.meta.url), "utf8");

const check = (condition, message) => assert.ok(condition, message);

// The Shopify app itself and its OAuth completion must use the same active dashboard origin.
check(
  /^application_url\s*=\s*"https:\/\/henvalt-dashboard\.pages\.dev\/?"/m.test(shopifyConfig),
  "Shopify application_url must target the active Cloudflare Pages dashboard",
);
check(
  /^embedded\s*=\s*false\s*$/m.test(shopifyConfig),
  "The Shopify app must remain configured as non-embedded",
);
check(
  !shopifyConfig.includes("henvalt-dashboard.lovable.app"),
  "The retired Lovable dashboard origin must not remain in Shopify app configuration",
);

// The deployed dashboard must call the merchant-scoped endpoint that exists in this repo.
check(
  /const API="https:\/\/[^"]+\/functions\/v1\/henvalt-merchant-dashboard/.test(html),
  "Dashboard must call the henvalt-merchant-dashboard Edge Function",
);
check(
  /fetch\(API\+"\?from="/.test(html),
  "Dashboard must pass its selected date range to the merchant dashboard API",
);
check(
  /id="headerlogin"/.test(html) && /headerlogin.*owneremail/.test(html),
  "A global sign-in action must be available outside the Delivery tab",
);
check(
  /id="headerconnect"/.test(html) && /headerconnect.*shopdomain/.test(html),
  "Signed-in merchants must have a global Connect Shopify action that opens the Shopify connection form",
);
check(
  /Connect Shopify store/.test(html) && /connect securely with Shopify/i.test(html),
  "The Shopify connection panel must clearly describe the merchant onboarding action",
);
check(
  /Authorization:"Bearer "\+token/.test(html),
  "Dashboard requests must carry the signed-in Supabase access token",
);
check(
  !/SUPABASE_SERVICE_ROLE_KEY|service_role/i.test(html),
  "A service-role credential must never be shipped to the browser",
);

// The endpoint must validate the session with Supabase Auth, then resolve the
// caller's single tenant and active Shopify connection before reading metrics.
check(
  /\/auth\/v1\/user/.test(api),
  "Dashboard API must validate the access token with Supabase Auth",
);
check(
  /tenant_memberships\?select=tenant_id/.test(api) &&
    /membership\.length !== 1/.test(api),
  "Dashboard API must require exactly one tenant membership",
);
check(
  /shopify_connections\?select=shop_domain/.test(api) &&
    /active=eq\.true/.test(api) &&
    /tenants\.status=eq\.ACTIVE/.test(api),
  "Dashboard API must require one active Shopify connection on an active tenant",
);
check(
  /rpc\/control_plane_dashboard_summary/.test(api),
  "Dashboard API must use the canonical control-plane summary RPC",
);
check(
  /p_shop_domain: connections\[0\]\.shop_domain/.test(api),
  "Summary RPC must be scoped to the verified connected shop",
);
check(
  /return reply\(200, \{ \.\.\.summary, range: \{ from, to \}, generatedAt:/.test(api),
  "Dashboard API must preserve the summary RPC response contract",
);
check(
  /"cache-control"\s*:\s*"no-store"/.test(api),
  "Dashboard responses must not be cached",
);

check(
  oauth.includes('const DASHBOARD_COMPLETION_URL = "https://henvalt-dashboard.pages.dev/";') &&
    oauth.includes("new URL(DASHBOARD_COMPLETION_URL)") &&
    !oauth.includes("henvalt-dashboard.lovable.app"),
  "Shopify OAuth must return merchants to the active Cloudflare dashboard, not the retired Lovable URL",
);

console.log("Dashboard integration contract: PASS");
