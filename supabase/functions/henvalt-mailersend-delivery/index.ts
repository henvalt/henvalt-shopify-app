import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { Client } from "jsr:@db/postgres@0.19.5";
import { createStrictDeliveryHandler } from "./strict-handler.mjs";

const DATABASE_URL = Deno.env.get("HENVALT_EGRESS_DB_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

const isSessionPoolerUrl = (() => {
  try {
    const parsed = new URL(DATABASE_URL);
    return parsed.hostname.endsWith(".pooler.supabase.com") && parsed.port === "5432";
  } catch {
    return false;
  }
})();

// Require Supabase Session Pooler (port 5432) in every environment. Never fall
// back to SUPABASE_DB_URL/direct or transaction-mode pooling: the design needs
// session advisory locks. One Client is closed after each handoff so an unlock
// failure cannot return a lock-bearing session to a reusable pool.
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
