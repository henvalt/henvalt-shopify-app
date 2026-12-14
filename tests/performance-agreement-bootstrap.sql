-- Extend verified-order fixture with the existing membership and billing
-- period shapes. Auth.uid is a fixture adapter; the production RPCs are real.
CREATE TYPE henvalt.member_role AS ENUM('OWNER','ADMIN','MEMBER');
CREATE TABLE henvalt.tenant_memberships(tenant_id uuid NOT NULL REFERENCES henvalt.tenants,user_id uuid NOT NULL,role henvalt.member_role NOT NULL,PRIMARY KEY(tenant_id,user_id));
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
GRANT USAGE ON SCHEMA henvalt,fixture TO authenticated,service_role;
CREATE TABLE henvalt.billing_periods(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),tenant_id uuid NOT NULL REFERENCES henvalt.tenants,period_start timestamptz NOT NULL,period_end timestamptz NOT NULL,status text NOT NULL,created_at timestamptz DEFAULT now(),UNIQUE(tenant_id,period_start,period_end));
CREATE UNIQUE INDEX fixture_one_measurement_per_ledger ON henvalt.billing_measurements(tenant_id,ledger_entry_id) WHERE ledger_entry_id IS NOT NULL;
-- Catalog-shaped billing-period helper; unchanged production helper semantics.
CREATE FUNCTION henvalt.get_or_create_billing_period(p_tenant_id uuid,p_period_start timestamptz,p_period_end timestamptz) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,henvalt,pg_temp AS $fn$
DECLARE v_period_id uuid;
BEGIN
 IF p_period_end<=p_period_start THEN RAISE EXCEPTION 'Billing period end must be after start'; END IF;
 SELECT id INTO v_period_id FROM henvalt.billing_periods WHERE tenant_id=p_tenant_id AND period_start=p_period_start AND period_end=p_period_end;
 IF v_period_id IS NOT NULL THEN RETURN v_period_id; END IF;
 INSERT INTO henvalt.billing_periods(tenant_id,period_start,period_end,status) VALUES(p_tenant_id,p_period_start,p_period_end,'OPEN') RETURNING id INTO v_period_id;
 RETURN v_period_id;
END;
$fn$;
INSERT INTO henvalt.tenant_memberships VALUES(fixture.id(1),fixture.id(101),'OWNER'),(fixture.id(2),fixture.id(102),'OWNER'),(fixture.id(1),fixture.id(103),'MEMBER');
-- Non-test account shape is intentionally used only in this offline database
-- to exercise the positive fee branch. No provider endpoint or credential.
INSERT INTO henvalt.billing_accounts(tenant_id,provider,plan_key,recurring_amount,henvalt_percentage,usage_cap_amount,currency,provider_subscription_id,usage_line_item_id,status,test_mode,activated_at)
 VALUES(fixture.id(1),'SHOPIFY','STARTER',0,10,1000,'USD','fixture-sub-a','fixture-line-a','ACTIVE',false,now()-interval '1 day'),
 (fixture.id(2),'SHOPIFY','STARTER',0,12.5,1000,'USD','fixture-sub-b','fixture-line-b','ACTIVE',false,now()-interval '1 day');
UPDATE henvalt.shopify_connections SET active=false WHERE id=fixture.id(13);
UPDATE henvalt.shopify_connections SET active=true WHERE id=fixture.id(11);
