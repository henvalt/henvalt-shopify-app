import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import postgres from "npm:postgres@3.4.7";
import { createDeliveryHandler } from "./handler.mjs";
import { createLockedEgress, directDatabaseUrl } from "./locked-egress.mjs";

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

const withAuthorizedEgress = sql ? createLockedEgress({
  transaction: async (work) => await sql.begin("isolation level read committed", async tx => {
    await tx`SET LOCAL statement_timeout = '2500ms'`;
    await tx`SET LOCAL idle_in_transaction_session_timeout = '12000ms'`;
    const authorize = async (input) => {
      const rows = await tx`SELECT henvalt.authorize_mailersend_locked_egress(
        ${input.tenantId}::uuid,${input.deliveryRequestId}::uuid,${input.recipient}::text,${input.sender}::text,
        ${input.fromName}::text,${input.replyTo}::text,${input.subject}::text,${input.html}::text,${input.text}::text,
        ${input.retryJobId}::uuid,${input.retryWorkerId}::text,${input.generationNumber}::integer
      ) AS token`;
      return rows[0]?.token ?? null;
    };
    return await work(authorize);
  }),
}) : undefined;

Deno.serve(createDeliveryHandler({ supabaseUrl, serviceRoleKey, withAuthorizedEgress }));
