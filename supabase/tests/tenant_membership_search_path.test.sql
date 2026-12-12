-- Disposable regression test for the private RLS membership predicate.
-- Apply candidate migrations 006 and 007 first. Read-only assertions only.

do $test$
declare
  v_config text[];
  v_definition text;
  v_policy_count integer;
  v_legacy_policy_count integer;
begin
  select p.proconfig, pg_get_functiondef(p.oid)
    into v_config, v_definition
  from pg_proc p
  where p.oid = 'private.is_tenant_member(uuid)'::regprocedure;

  if v_config is null or not ('search_path=""' = any(v_config)) then
    raise exception 'private.is_tenant_member must use an empty search_path; got %', v_config;
  end if;

  if position('henvalt.tenant_memberships' in v_definition) = 0
     or position('auth.uid()' in v_definition) = 0 then
    raise exception 'private helper lost its fully-qualified membership or auth identity reference';
  end if;

  if not has_schema_privilege('authenticated', 'private', 'USAGE') then
    raise exception 'authenticated role lacks private schema USAGE required by RLS';
  end if;

  if has_schema_privilege('anon', 'private', 'USAGE') then
    raise exception 'anon role unexpectedly has private schema USAGE';
  end if;

  if not has_function_privilege(
    'authenticated', 'private.is_tenant_member(uuid)', 'EXECUTE'
  ) then
    raise exception 'authenticated role cannot execute the RLS membership predicate';
  end if;

  if has_function_privilege(
    'authenticated', 'henvalt.is_tenant_member(uuid)', 'EXECUTE'
  ) then
    raise exception 'authenticated role can still call the exposed legacy membership RPC';
  end if;

  select count(*) into v_policy_count
  from pg_policies
  where schemaname='henvalt'
    and (
      coalesce(qual,'') like '%private.is_tenant_member(%'
      or coalesce(with_check,'') like '%private.is_tenant_member(%'
    );

  select count(*) into v_legacy_policy_count
  from pg_policies
  where schemaname='henvalt'
    and (
      coalesce(qual,'') like '%henvalt.is_tenant_member(%'
      or coalesce(with_check,'') like '%henvalt.is_tenant_member(%'
    );

  if v_policy_count < 1 or v_legacy_policy_count <> 0 then
    raise exception 'tenant RLS policies were not fully moved to private helper (new %, old %)',
      v_policy_count, v_legacy_policy_count;
  end if;
end;
$test$;
