import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const cors = {
  "access-control-allow-origin": "*",
  "access-control-allow-headers": "authorization, apikey, content-type, x-client-info",
  "access-control-allow-methods": "GET, POST, OPTIONS",
  "content-type": "application/json; charset=utf-8",
  "cache-control": "no-store",
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: cors });

async function rest(path: string, method = "GET", body?: unknown) {
  const response = await fetch(SUPABASE_URL + "/rest/v1/" + path, {
    method,
    redirect: "error",
    headers: {
      apikey: SERVICE_ROLE_KEY,
      authorization: "Bearer " + SERVICE_ROLE_KEY,
      "content-type": "application/json",
      "accept-profile": "henvalt",
      "content-profile": "henvalt",
      ...(body === undefined ? {} : { Prefer: "return=representation" }),
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  if (!response.ok) throw new Error("DATABASE_LOOKUP_FAILED");
  return await response.json();
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  const view = new URL(req.url).searchParams.get("view");
  const agreementView = view === "performance-agreement";
  const recoveryView = view === "recovery-controls";
  if (req.method !== "GET" && !(req.method === "POST" && (agreementView || recoveryView))) return reply(405, { error: "method_not_allowed" });
  try {
    if (!SUPABASE_URL || !SERVICE_ROLE_KEY || !ANON_KEY) {
      return reply(503, { error: "dashboard_not_configured" });
    }
    const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
    if (!token) return reply(401, { error: "sign_in_required" });

    // Validate the Supabase access token against Auth; do not trust decoded JWT claims.
    const authResponse = await fetch(SUPABASE_URL + "/auth/v1/user", {
      redirect: "error",
      headers: { apikey: ANON_KEY, authorization: "Bearer " + token },
    });
    if (!authResponse.ok) return reply(401, { error: "invalid_session" });
    const user = await authResponse.json();
    if (typeof user.id !== "string") return reply(401, { error: "invalid_session" });

    const readMembership = () => rest("tenant_memberships?select=tenant_id&user_id=eq." +
      encodeURIComponent(user.id) + "&limit=2");
    const membership = await readMembership();
    if (!Array.isArray(membership) || membership.length !== 1 || !membership[0].tenant_id) {
      return reply(403, { error: "one_active_tenant_membership_required" });
    }
    const tenantId = membership[0].tenant_id;
    const readConnections = () => rest("shopify_connections?select=id,shop_domain,active,tenants!inner(status)&tenant_id=eq." +
      encodeURIComponent(tenantId) + "&active=eq.true&tenants.status=eq.ACTIVE&limit=2");
    const connections = await readConnections();
    if (!Array.isArray(connections) || connections.length !== 1 ||
        typeof connections[0].id !== "string" || typeof connections[0].shop_domain !== "string") {
      return reply(409, { error: "active_shop_connection_required" });
    }

    const connectionId = connections[0].id;
    const u = new URL(req.url);
    if (agreementView || recoveryView) {
      if (u.searchParams.get("connectionId") !== connectionId) return reply(409, { error: "active_shop_connection_required" });
      const args: Record<string, unknown> = { p_connection_id: connectionId };
      let rpc = recoveryView ? "merchant_recovery_controls" : "merchant_performance_agreement";
      if (req.method === "POST") {
        if (Deno.env.get("HENVALT_STAGE_NO_SEND") === "true") return reply(403, { error: "merchant_mutation_disabled" });
        let body;
        try { body = await req.json(); } catch { return reply(400, { error: "invalid_agreement_acceptance" }); }
        if (recoveryView) {
          if (!body || body.confirmed !== true || typeof body.enabled !== "boolean") return reply(400, { error: "invalid_recovery_control" });
          rpc = "set_merchant_recovery_enabled";
          Object.assign(args, { p_enabled: body.enabled });
        } else {
        if (!body || body.confirmed !== true || typeof body.agreementId !== "string" ||
          !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(body.agreementId) ||
          typeof body.version !== "string" || body.version.length < 1 || body.version.length > 100 ||
          typeof body.termsSha256 !== "string" || !/^[a-f0-9]{64}$/.test(body.termsSha256)) {
          return reply(400, { error: "invalid_agreement_acceptance" });
        }
        if (body.action !== undefined && body.action !== "accept" && body.action !== "withdraw") return reply(400, { error: "invalid_agreement_action" });
        rpc = body.action === "withdraw" ? "withdraw_performance_agreement" : "accept_performance_agreement";
        Object.assign(args, { p_agreement_id: body.agreementId, p_version: body.version, p_terms_sha256: body.termsSha256 });
        }
      }
      // Use the authenticated actor's JWT, not the service role, for commercial acceptance.
      const response = await fetch(SUPABASE_URL + "/rest/v1/rpc/" + rpc, {
        method: "POST", redirect: "error",
        headers: { apikey: ANON_KEY, authorization: "Bearer " + token, "content-type": "application/json", "accept-profile": "henvalt", "content-profile": "henvalt" },
        body: JSON.stringify(args),
      });
      if (!response.ok) return reply(response.status === 401 || response.status === 403 ? 403 : 409, { error: "agreement_unavailable_or_changed" });
      const agreement = await response.json();
      if (agreement?.connectionId !== connectionId) return reply(409, { error: "agreement_scope_changed" });
      const currentMembership = await readMembership();
      if (!Array.isArray(currentMembership) || currentMembership.length !== 1 || currentMembership[0].tenant_id !== tenantId) return reply(403, { error: "one_active_tenant_membership_required" });
      const currentConnections = await readConnections();
      if (!Array.isArray(currentConnections) || currentConnections.length !== 1 || currentConnections[0].id !== connectionId || currentConnections[0].shop_domain !== connections[0].shop_domain) return reply(409, { error: "active_shop_connection_required" });
      return reply(200, agreement);
    }
    const validDate = (v: string) => {
      if (!/^\d{4}-\d{2}-\d{2}$/.test(v) || v.startsWith("0000-")) return false;
      const parsed = new Date(v + "T00:00:00.000Z");
      return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === v;
    };
    const requestedFrom = u.searchParams.get("from");
    const requestedTo = u.searchParams.get("to");
    if ((requestedFrom !== null && !validDate(requestedFrom)) ||
        (requestedTo !== null && !validDate(requestedTo))) {
      return reply(400, { error: "invalid_date_range" });
    }
    const today = new Date().toISOString().slice(0, 10);
    const from = requestedFrom ??
      new Date(Date.now() - 29 * 86400000).toISOString().slice(0, 10);
    const to = requestedTo ?? today;
    if (to < from || Date.parse(to) - Date.parse(from) > 366 * 86400000) {
      return reply(400, { error: "invalid_date_range" });
    }
    const requestedGranularity = u.searchParams.get("granularity");
    const granularity = ["day", "week", "month"].includes(requestedGranularity ?? "")
      ? requestedGranularity!
      : "day";

    const summaryResponse = await fetch(SUPABASE_URL + "/rest/v1/rpc/control_plane_dashboard_summary", {
      method: "POST",
      redirect: "error",
      headers: {
        apikey: SERVICE_ROLE_KEY,
        authorization: "Bearer " + SERVICE_ROLE_KEY,
        "content-type": "application/json",
        "accept-profile": "henvalt",
        "content-profile": "henvalt",
      },
      body: JSON.stringify({
        p_shop_domain: connections[0].shop_domain,
        p_from: from + "T00:00:00.000Z",
        p_to: to + "T00:00:00.000Z",
      }),
    });
    if (!summaryResponse.ok) throw new Error("SUMMARY_QUERY_FAILED");
    const summary = await summaryResponse.json();
    if (!summary || summary.linked !== true) return reply(409, { error: "shop_not_connected" });
    if (summary.shopName !== connections[0].shop_domain || summary.connectionId !== connectionId ||
        !Array.isArray(summary.ledger)) throw new Error("SUMMARY_CONNECTION_MISMATCH");

    const seriesResponse = await fetch(SUPABASE_URL + "/rest/v1/rpc/control_plane_revenue_series", {
      method: "POST",
      redirect: "error",
      headers: {
        apikey: SERVICE_ROLE_KEY,
        authorization: "Bearer " + SERVICE_ROLE_KEY,
        "content-type": "application/json",
        "accept-profile": "henvalt",
        "content-profile": "henvalt",
      },
      body: JSON.stringify({
        p_shop_domain: connections[0].shop_domain,
        p_from: from + "T00:00:00.000Z",
        p_to: to + "T00:00:00.000Z",
        p_granularity: granularity,
      }),
    });
    if (!seriesResponse.ok) throw new Error("REVENUE_SERIES_QUERY_FAILED");
    const revenue = await seriesResponse.json();

    if (revenue?.connectionId !== connectionId || !Array.isArray(revenue.series)) {
      throw new Error("SERIES_CONNECTION_MISMATCH");
    }
    // Recheck the authorization boundary before releasing an in-flight result.
    const currentMembership = await readMembership();
    if (!Array.isArray(currentMembership) || currentMembership.length !== 1 ||
        currentMembership[0].tenant_id !== tenantId) {
      return reply(403, { error: "one_active_tenant_membership_required" });
    }
    const currentConnections = await readConnections();
    if (!Array.isArray(currentConnections) || currentConnections.length !== 1 ||
        currentConnections[0].id !== connectionId ||
        currentConnections[0].shop_domain !== connections[0].shop_domain) {
      return reply(409, { error: "active_shop_connection_required" });
    }

    return reply(200, {
      ...summary,
      ledger: summary.ledger,
      revenueSeries: revenue.series,
      revenueComparison: {
        currentRevenue: revenue?.current_revenue ?? summary.metrics?.revenueRecovered ?? 0,
        previousRevenue: revenue?.previous_revenue ?? 0,
        changePercent: revenue?.change_percent ?? null,
        previousFrom: revenue?.previous_from ?? null,
        previousTo: revenue?.previous_to ?? null,
      },
      range: { from, to, granularity },
      generatedAt: new Date().toISOString(),
    });
  } catch {
    return reply(500, { error: "dashboard_unavailable" });
  }
});