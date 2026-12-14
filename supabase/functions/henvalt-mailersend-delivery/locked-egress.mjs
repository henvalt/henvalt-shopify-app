// The transaction adapter must not commit or release its connection before the
// callback settles. The durable generation fence has already committed.
export function createLockedEgress({ transaction, clock = () => performance.now(), timeout = ms => AbortSignal.timeout(ms) }) {
  if (typeof transaction !== "function") throw new TypeError("transaction required");
  return async function withAuthorizedEgress(input, send) {
    const started = clock();
    return await transaction(async (authorize) => {
      const currentToken = await authorize(input);
      if (typeof currentToken !== "string" || currentToken.length < 20 || currentToken.length > 512 ||
          currentToken !== input.claimedToken || clock() - started > 2500) return null;
      // Do not await any other operation between the authorization and dispatch.
      // Hold the SQL transaction until send settles, including reading the body.
      return await send(currentToken, timeout(5000));
    });
  };
}

export function directDatabaseUrl(value, supabaseUrl) {
  try {
    const api = new URL(supabaseUrl);
    const db = new URL(value);
    const project = api.hostname.match(/^([a-z0-9]+)\.supabase\.co$/)?.[1];
    if (api.protocol !== "https:" || !project || !["postgres:", "postgresql:"].includes(db.protocol) ||
        db.hostname !== "db." + project + ".supabase.co" || (db.port && db.port !== "5432") ||
        db.pathname !== "/postgres" || !db.username || !db.password ||
        db.search || db.hash) return null;
    return db.href;
  } catch { return null; }
}
