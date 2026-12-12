-- Disposable privilege regression test for legacy tenant-wide redaction RPCs.
-- Apply candidate migration 005 first. No data is inserted or changed.

do $test$
begin
  if has_function_privilege(
    'service_role',
    'henvalt.redact_shopify_customer_data(uuid,text,text)',
    'EXECUTE'
  ) then
    raise exception 'service_role can still execute tenant-wide customer redaction';
  end if;

  if has_function_privilege(
    'service_role',
    'henvalt.redact_shopify_shop_data(uuid)',
    'EXECUTE'
  ) then
    raise exception 'service_role can still execute tenant-wide shop redaction';
  end if;

  if has_function_privilege(
    'anon',
    'henvalt.redact_shopify_customer_data(uuid,text,text)',
    'EXECUTE'
  ) or has_function_privilege(
    'authenticated',
    'henvalt.redact_shopify_customer_data(uuid,text,text)',
    'EXECUTE'
  ) then
    raise exception 'public API role can still execute tenant-wide customer redaction';
  end if;

  if to_regprocedure('henvalt.redact_shopify_customer_data_checked(uuid,text,text)') is not null then
    if has_function_privilege(
      'service_role',
      to_regprocedure('henvalt.redact_shopify_customer_data_checked(uuid,text,text)'),
      'EXECUTE'
    ) then
      raise exception 'service_role can still execute checked tenant-wide customer redaction wrapper';
    end if;
  end if;

  if has_function_privilege(
    'anon',
    'henvalt.redact_shopify_shop_data(uuid)',
    'EXECUTE'
  ) or has_function_privilege(
    'authenticated',
    'henvalt.redact_shopify_shop_data(uuid)',
    'EXECUTE'
  ) then
    raise exception 'public API role can still execute tenant-wide shop redaction';
  end if;
end;
$test$;
