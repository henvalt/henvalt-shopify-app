import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { Client } from "jsr:@db/postgres@0.19.5";
import { createStrictDeliveryHandler } from "./strict-handler.mjs";

const IS_HOSTED = Boolean(Deno.env.get("DENO_DEPLOYMENT_ID"));
const SESSION_POOLER_URL = Deno.env.get("HENVALT_EGRESS_DB_URL") ?? "";
const LOCAL_DATABASE_URL = IS_HOSTED ? "" : (Deno.env.get("SUPABASE_DB_URL") ?? "");
const DATABASE_URL = SESSION_POOLER_URL || LOCAL_DATABASE_URL;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

const isSessionPoolerUrl = (() => {
  if (!IS_HOSTED) return true;
  try {
    const parsed = new URL(SESSION_POOLER_URL);
    return parsed.hostname.endsWith(".pooler.supabase.com") && parsed.port === "5432";
  } catch {
    return false;
  }
})();

// Hosted sends require the Supabase Session Pooler (port 5432). Transaction
// mode drops session advisory locks; direct connections reserve one database
// connection per Edge isolate and can exhaust small project connection limits.
// Use one Client per invocation and close it after handoff so an unlock failure
// cannot return a session with a stale advisory lock to a reusable pool.
const acquireDbSession = async () => {
  if (!DATABASE_URL || !isSessionPoolerUrl) {
    throw new Error("HENVALT_EGRESS_DB_URL session pooler is required");
  }
  const client = new Client(DATABASE_URL);
  await client.connect();
  return {
    queryObject: (query: string, args: unknown[] = []) => client.queryObject(query, args),
    release: () => client.end(),
  };
};

Deno.serve(createStrictDeliveryHandler({
  serviceRoleKey: SERVICE_ROLE_KEY,
  acquireDbSession,
}));
