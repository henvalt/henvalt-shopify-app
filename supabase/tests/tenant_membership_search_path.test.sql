-- Candidate regression test for the SECURITY DEFINER tenant membership helper.
-- Run after migration 006 in a disposable PostgreSQL database.
-- This test is read-only.

do $test$
declare
  v_config text[];
  v_definition text;
begin
  select p.proconfig, pg_get_functiondef(p.oid)
    into v_config, v_definition
  from pg_proc p
  where p.oid = 'henvalt.is_tenant_member(uuid)'::regprocedure;

  if v_config is null or not ('search_path=""' = any(v_config)) then
    raise exception 'is_tenant_member must use an empty search_path; got %', v_config;
  end if;

  if position('henvalt.tenant_memberships' in v_definition) = 0
     or position('auth.uid()' in v_definition) = 0 then
    raise exception 'is_tenant_member body lost its fully-qualified membership or auth identity reference';
  end if;

  if not has_function_privilege(
    'authenticated',
    'henvalt.is_tenant_member(uuid)',
    'EXECUTE'
  ) then
    raise exception 'authenticated role cannot execute the RLS membership predicate';
  end if;
end;
$test$;
