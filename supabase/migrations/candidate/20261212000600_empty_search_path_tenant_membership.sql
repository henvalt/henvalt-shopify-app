-- Candidate hardening for the RLS membership predicate.
-- The function is intentionally callable by authenticated because RLS policies
-- invoke it. Its only result is whether auth.uid() belongs to the supplied tenant.
-- All object references in the body are schema-qualified, so an empty search_path
-- is safe and removes schema-shadowing risk from this SECURITY DEFINER routine.

alter function henvalt.is_tenant_member(uuid)
  set search_path = '';
