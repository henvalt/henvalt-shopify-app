-- CANDIDATE ONLY. Move the RLS membership predicate out of the exposed API schema.
-- Requires migrations 006 and a project API configuration that does NOT expose
-- the Supabase `private` schema. No data rows are changed.
begin;

create schema if not exists private authorization postgres;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated;

create or replace function private.is_tenant_member(p_tenant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $function$
  select exists (
    select 1
    from henvalt.tenant_memberships tm
    where tm.tenant_id = p_tenant_id
      and tm.user_id = auth.uid()
  );
$function$;

revoke all on function private.is_tenant_member(uuid) from public, anon;
grant execute on function private.is_tenant_member(uuid) to authenticated;

-- Preserve every policy's command, roles, USING expression, and WITH CHECK
-- expression; only replace the helper reference. This avoids hand-maintaining
-- a long list of tenant policies as tables evolve.
do $block$
declare
  v_policy record;
  v_sql text;
begin
  for v_policy in
    select schemaname, tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'henvalt'
      and (
        coalesce(qual, '') like '%henvalt.is_tenant_member(%'
        or coalesce(with_check, '') like '%henvalt.is_tenant_member(%'
      )
  loop
    v_sql := format(
      'alter policy %I on %I.%I',
      v_policy.policyname, v_policy.schemaname, v_policy.tablename
    );

    if v_policy.qual is not null then
      v_sql := v_sql || format(
        ' using (%s)',
        replace(v_policy.qual, 'henvalt.is_tenant_member', 'private.is_tenant_member')
      );
    end if;

    if v_policy.with_check is not null then
      v_sql := v_sql || format(
        ' with check (%s)',
        replace(v_policy.with_check, 'henvalt.is_tenant_member', 'private.is_tenant_member')
      );
    end if;

    execute v_sql;
  end loop;
end;
$block$;

-- The old helper is no longer referenced by policies and must not remain
-- callable as an RPC from the exposed henvalt schema.
revoke all on function henvalt.is_tenant_member(uuid)
  from public, anon, authenticated, service_role;

commit;
