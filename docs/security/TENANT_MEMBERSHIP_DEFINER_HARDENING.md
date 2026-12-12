# Tenant membership SECURITY DEFINER hardening

## Finding

The production henvalt.is_tenant_member(uuid) helper is a SECURITY DEFINER
SQL function owned by postgres, callable by authenticated, and used by
tenant-isolation RLS policies across the henvalt schema. Its current
search_path is henvalt, pg_temp.

The function returns only the membership boolean for auth.uid() and the
provided tenant ID. Authenticated execution is required by the current RLS
policies; revoking it would break those policies rather than improve isolation.

## Candidate mitigation

Candidate migration 20261212000600_empty_search_path_tenant_membership.sql
sets the function's search path to empty. The function body already uses
schema-qualified references (henvalt.tenant_memberships and auth.uid()),
so no name resolution should depend on an ambient search path.

The regression test checks the function configuration, fully-qualified
references, and continued authenticated execution.

## Safety and validation

- Candidate only; not applied to staging or production.
- No RLS policies or membership data are changed.
- PostgreSQL migration/test execution remains pending in a disposable database.
