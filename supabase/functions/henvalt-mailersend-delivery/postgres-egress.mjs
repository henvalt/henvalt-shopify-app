import { createLockedEgress } from "./locked-egress.mjs";

// The PostgreSQL client must use a direct connection, with no reconnect inside
// a transaction callback. This module is shared with the disposable SQL tests.
export function createPostgresLockedEgress(sql) {
  return createLockedEgress({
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
  });
}
