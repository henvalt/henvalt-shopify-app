import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import postgres from "npm:postgres@3.4.7";
import { createDeliveryHandler } from "./handler.mjs";
import { directDatabaseUrl } from "./locked-egress.mjs";
import { createPostgresLockedEgress } from "./postgres-egress.mjs";

const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
// No fallback to a transaction pooler, PostgREST, or another project.
// A separately approved least-privilege database login must be provisioned.
const url = directDatabaseUrl(Deno.env.get("HENVALT_DELIVERY_DIRECT_DATABASE_URL") ?? "", supabaseUrl);
const sql = url ? postgres(url, {
  max: 1,
  prepare: false,
  connect_timeout: 3,
  idle_timeout: 10,
  ssl: { rejectUnauthorized: true },
  onnotice: () => {},
}) : null;

const withAuthorizedEgress = sql ? createPostgresLockedEgress(sql) : undefined;

Deno.serve(createDeliveryHandler({ supabaseUrl, serviceRoleKey, withAuthorizedEgress }));
