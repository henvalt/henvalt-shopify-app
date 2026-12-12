# Tenant membership SECURITY DEFINER hardening

## Finding

The production `henvalt.is_tenant_member(uuid)` helper is a SECURITY DEFINER
SQL function owned by `postgres`, callable by `authenticated`, and used by
tenant-isolation RLS policies across the `henvalt` schema. Its original
search_path was `henvalt, pg_temp`.

The function returns only the membership boolean for `auth.uid()` and the
provided tenant ID. Authenticated execution is required by the RLS policies;
simply revoking it would break those policies.

A fresh Supabase security-advisor check also confirms that the function is
directly callable through the exposed API as
`/rest/v1/rpc/is_tenant_member`. This permits a signed-in user to probe
membership for arbitrary tenant UUIDs. It does not return tenant records, but
the direct membership oracle is unnecessary API surface.

## Candidate mitigation

- Candidate migration `20261212000600_empty_search_path_tenant_membership.sql`
  sets the legacy helper's search_path to empty. Its body already uses
  schema-qualified references (`henvalt.tenant_memberships` and
  `auth.uid()`).
- Candidate migration `20261212000700_private_tenant_membership_helper.sql`
  creates `private.is_tenant_member(uuid)` as a SECURITY DEFINER function
  with an empty search_path, moves every `henvalt` RLS policy reference to
  that private-schema helper, and revokes authenticated execution on the old
  exposed `henvalt.is_tenant_member(uuid)` function.
- The new private helper still grants authenticated EXECUTE and schema USAGE
  because the RLS policy expressions need those privileges. The `private`
  schema must remain excluded from Supabase's exposed API schemas; verify this
  in project API settings before applying the migration.
- The updated regression test checks the new helper's configuration and
  qualified references, confirms policies now call it, and confirms the old
  exposed helper is no longer executable by authenticated users.

## Live policy inventory

Read-only production inspection found 26 policy expressions referencing
`henvalt.is_tenant_member`, including tenant isolation policies and the
tenant-membership insert/update policies. The candidate migration updates
those expressions dynamically while preserving each policy's command,
roles, USING expression, and WITH CHECK expression.

The live production and staging schemas did not contain a `private` schema
at the time of inspection. No policies, privileges, or membership data have
been changed in either live environment.

## Safety and validation

- Candidate only; not applied to staging or production.
- The migration changes policy expressions and function grants, not membership
  rows or tenant data.
- PostgreSQL migration/test execution remains pending in a disposable database.
- The Supabase security advisor must be rerun after a separately approved
  migration to verify that the direct exposed RPC warning is gone.
