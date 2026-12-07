import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { Pool } from "jsr:@db/postgres@0.19.5";
import { createStrictDeliveryHandler } from "./strict-handler.mjs";

const DATABASE_URL = Deno.env.get("SUPABASE_DB_URL") ?? "";
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

// One pinned PostgreSQL session per isolate. Session advisory locks must never
// pass through a transaction-mode pooler or hop between backend sessions.
const pool = DATABASE_URL ? new Pool(DATABASE_URL, 1, true) : null;

const acquireDbSession = async () => {
  if (!pool) throw new Error("SUPABASE_DB_URL is unavailable");
  const connection = await pool.connect();
  return {
    queryObject: (query: string, args: unknown[] = []) => connection.queryObject(query, args),
    release: () => connection.release(),
  };
};

Deno.serve(createStrictDeliveryHandler({
  serviceRoleKey: SERVICE_ROLE_KEY,
  acquireDbSession,
}));
