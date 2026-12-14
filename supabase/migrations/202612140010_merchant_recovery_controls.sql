-- Expose the existing recoveryEnabled setting, not a second send switch.
-- Nothing in this migration enables recovery or provider dispatch.
BEGIN;
CREATE OR REPLACE FUNCTION henvalt.merchant_recovery_controls(p_connection_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; v_settings jsonb; v_owner boolean; v_global boolean; v_funded boolean; v_flows int;
BEGIN
 v_tenant:=henvalt.lock_performance_agreement_workspace(p_connection_id,false);
 SELECT settings INTO v_settings FROM henvalt.tenants WHERE id=v_tenant;
 SELECT role::text='OWNER' INTO v_owner FROM henvalt.tenant_memberships WHERE tenant_id=v_tenant AND user_id=auth.uid();
 v_global:=henvalt.provider_sending_is_enabled() IS TRUE;
 SELECT count(*)::int INTO v_flows FROM jsonb_array_elements(CASE
   WHEN jsonb_typeof(v_settings#>'{henvalt_app,recovery,flows}')='array' THEN v_settings#>'{henvalt_app,recovery,flows}' ELSE '[]'::jsonb END) flow
 WHERE flow->>'enabled'='true' AND flow->>'eventType' IN ('abandoned_checkout','abandoned_cart','browse_abandonment','payment_failure');
 SELECT EXISTS(SELECT 1 FROM henvalt.performance_agreements pa JOIN henvalt.billing_accounts ba ON ba.tenant_id=pa.tenant_id
   WHERE pa.tenant_id=v_tenant AND pa.shopify_connection_id=p_connection_id AND pa.status='ACCEPTED'
     AND pa.accepted_by IS NOT NULL AND pa.effective_at<=clock_timestamp() AND pa.terminated_at IS NULL
     AND ba.provider='SHOPIFY' AND ba.status='ACTIVE' AND ba.test_mode IS FALSE AND ba.activated_at IS NOT NULL AND ba.cancelled_at IS NULL
     AND ba.provider_subscription_id=pa.provider_subscription_id AND ba.usage_line_item_id=pa.usage_line_item_id
     AND ba.henvalt_percentage=pa.henvalt_percentage AND ba.currency=pa.currency
     AND ba.monthly_email_limit>0 AND ba.usage_cap_amount>0) INTO v_funded;
 RETURN jsonb_build_object('connectionId',p_connection_id,'recoveryEnabled',coalesce(v_settings#>>'{henvalt_app,recoveryEnabled}'='true',false),
 'globalProviderEnabled',v_global,'acceptedAgreementEligible',v_funded,'enabledFlowCount',v_flows,
 'canManage',coalesce(v_owner,false),'canEnable',coalesce(v_owner,false) AND v_global AND v_funded AND v_flows>0);
END;
$fn$;
CREATE OR REPLACE FUNCTION henvalt.set_merchant_recovery_enabled(p_connection_id uuid,p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,auth,pg_temp AS $fn$
DECLARE v_tenant uuid; state jsonb; before_enabled boolean;
BEGIN
 v_tenant:=henvalt.lock_performance_agreement_workspace(p_connection_id,true);
 IF p_enabled IS NULL THEN RAISE EXCEPTION 'RECOVERY_CONTROL_EXPLICIT_STATE_REQUIRED' USING ERRCODE='22023'; END IF;
 -- Match the commercial interlock's lock order. A concurrent dispatch keeps
 -- the authoritative tenant table locked until its bounded request finishes.
 PERFORM 1 FROM henvalt.billing_accounts WHERE tenant_id=v_tenant FOR UPDATE;
 state:=henvalt.merchant_recovery_controls(p_connection_id);
 IF p_enabled AND state->>'canEnable'<>'true' THEN RAISE EXCEPTION 'RECOVERY_ENABLE_PRECONDITIONS_REQUIRED' USING ERRCODE='23514'; END IF;
 before_enabled:=(state->>'recoveryEnabled')::boolean;
 IF before_enabled IS DISTINCT FROM p_enabled THEN
  UPDATE henvalt.tenants SET settings=jsonb_set(coalesce(settings,'{}'::jsonb),'{henvalt_app}',
    (CASE WHEN jsonb_typeof(settings->'henvalt_app')='object' THEN settings->'henvalt_app' ELSE '{}'::jsonb END)||jsonb_build_object('recoveryEnabled',p_enabled),true)
  WHERE id=v_tenant;
  INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,actor_type,actor_reference,payload)
  VALUES(v_tenant,CASE WHEN p_enabled THEN 'MERCHANT_RECOVERY_RESUMED' ELSE 'MERCHANT_RECOVERY_STOPPED' END,'shopify_connection',
    p_connection_id,'MERCHANT',auth.uid()::text,jsonb_build_object('recoveryEnabled',p_enabled,'previous',before_enabled));
 END IF;
 RETURN henvalt.merchant_recovery_controls(p_connection_id);
END;
$fn$;
REVOKE ALL ON FUNCTION henvalt.merchant_recovery_controls(uuid),henvalt.set_merchant_recovery_enabled(uuid,boolean) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION henvalt.merchant_recovery_controls(uuid),henvalt.set_merchant_recovery_enabled(uuid,boolean) TO authenticated;
COMMIT;
