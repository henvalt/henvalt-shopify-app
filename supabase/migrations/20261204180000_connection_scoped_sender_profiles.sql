-- Per-Shopify-connection sender compliance profiles.
-- Depends on connection lineage migration 202611260007 and its
-- recovery_interventions.shopify_connection_id propagation.
-- No historical tenant-wide profile is copied to stores: each store must
-- reconfirm its own legal sender details before its email footer is rendered.
BEGIN;

CREATE TABLE IF NOT EXISTS henvalt.shopify_sender_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES henvalt.tenants(id) ON DELETE CASCADE,
  shopify_connection_id uuid NOT NULL REFERENCES henvalt.shopify_connections(id) ON DELETE CASCADE,
  profile jsonb NOT NULL CHECK (jsonb_typeof(profile) = 'object'),
  complete boolean NOT NULL DEFAULT false,
  postal_address_present boolean NOT NULL DEFAULT false,
  confirmed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT shopify_sender_profiles_connection_unique UNIQUE (shopify_connection_id),
  CONSTRAINT shopify_sender_profiles_tenant_connection_unique UNIQUE (tenant_id, shopify_connection_id)
);

CREATE INDEX IF NOT EXISTS shopify_sender_profiles_tenant_idx
  ON henvalt.shopify_sender_profiles(tenant_id);

ALTER TABLE henvalt.shopify_sender_profiles ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE henvalt.shopify_sender_profiles FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION henvalt.render_shopify_sender_identity_footer(
  p_shopify_connection_id uuid,
  p_html text
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_profile jsonb;
  v_lines text;
  v_html text := COALESCE(p_html,'');
  v_contact text;
  v_website text;
BEGIN
  IF p_shopify_connection_id IS NULL THEN
    RAISE EXCEPTION 'SENDER_PROFILE_CONNECTION_REQUIRED';
  END IF;
  -- A marker is presentation only, never authorization. Strip previously
  -- rendered footer blocks, reject malformed reserved markers, and rebuild
  -- from the currently confirmed profile on every render.
  v_html := regexp_replace(
    v_html,
    '<div[^>]*data-henvalt-sender-footer="v1"[^>]*>.*?</div>',
    '',
    'gis'
  );
  IF position('data-henvalt-sender-footer=' in lower(v_html)) > 0 THEN
    RAISE EXCEPTION 'SENDER_FOOTER_RESERVED_MARKER_INVALID';
  END IF;

  SELECT sp.profile INTO v_profile
  FROM henvalt.shopify_sender_profiles sp
  JOIN henvalt.shopify_connections sc
    ON sc.id=sp.shopify_connection_id
   AND sc.tenant_id=sp.tenant_id
   AND sc.active IS TRUE
  JOIN henvalt.tenants t
    ON t.id=sp.tenant_id
   AND t.status='ACTIVE'
  WHERE sp.shopify_connection_id=p_shopify_connection_id
    AND sp.complete IS TRUE
    AND sp.postal_address_present IS TRUE
    AND sp.confirmed_at IS NOT NULL;

  IF v_profile IS NULL OR jsonb_typeof(v_profile)<>'object' THEN
    RAISE EXCEPTION 'SHOPIFY_SENDER_PROFILE_INCOMPLETE';
  END IF;

  v_contact:=NULLIF(btrim(v_profile->>'contact_email'),'');
  v_website:=NULLIF(btrim(v_profile->>'website'),'');
  v_lines:=
    '<div data-henvalt-sender-footer="v1" style="margin-top:24px;padding-top:16px;border-top:1px solid #e5e7eb;font-size:12px;line-height:1.5;color:#6b7280;">'||
    '<p style="margin:0 0 4px;"><strong>'||replace(replace(replace(COALESCE(v_profile->>'legal_business_name',''),'&','&amp;'),'<','&lt;'),'>','&gt;')||'</strong></p>'||
    '<p style="margin:0;">'||
    replace(replace(replace(COALESCE(v_profile->>'address_line_1',''),'&','&amp;'),'<','&lt;'),'>','&gt;')||
    CASE WHEN NULLIF(v_profile->>'address_line_2','') IS NOT NULL THEN ', '||replace(replace(replace(v_profile->>'address_line_2','&','&amp;'),'<','&lt;'),'>','&gt;') ELSE '' END||
    ', '||replace(replace(replace(COALESCE(v_profile->>'city',''),'&','&amp;'),'<','&lt;'),'>','&gt;')||
    CASE WHEN NULLIF(v_profile->>'region','') IS NOT NULL THEN ', '||replace(replace(replace(v_profile->>'region','&','&amp;'),'<','&lt;'),'>','&gt;') ELSE '' END||
    CASE WHEN NULLIF(v_profile->>'postal_code','') IS NOT NULL THEN ' '||replace(replace(replace(v_profile->>'postal_code','&','&amp;'),'<','&lt;'),'>','&gt;') ELSE '' END||
    ', '||replace(replace(replace(COALESCE(v_profile->>'country_name',v_profile->>'country_code',''),'&','&amp;'),'<','&lt;'),'>','&gt;')||
    '</p>'||
    CASE WHEN v_contact IS NOT NULL THEN '<p style="margin:4px 0 0;">Contact: '||replace(replace(replace(v_contact,'&','&amp;'),'<','&lt;'),'>','&gt;')||'</p>' ELSE '' END||
    CASE WHEN v_website IS NOT NULL THEN '<p style="margin:4px 0 0;"><a href="'||replace(replace(replace(v_website,'&','&amp;'),'"','&quot;'),'<','&lt;')||'" rel="noopener noreferrer">'||replace(replace(replace(v_website,'&','&amp;'),'<','&lt;'),'>','&gt;')||'</a></p>' ELSE '' END||
    '</div>';

  IF position('</body>' in lower(v_html))>0 THEN
    RETURN regexp_replace(v_html,'</body>',v_lines||'</body>','i');
  END IF;
  RETURN v_html||v_lines;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.render_shopify_sender_identity_footer(uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;

DO $patch$
DECLARE
  v_oid regprocedure;
  v_definition text;
  v_patched text;
  v_old text;
  v_new text;
BEGIN
  -- Preserve the deployed validation/reactivation logic, but move the profile
  -- write to a row keyed by the exact active Shopify connection.
  v_oid := to_regprocedure('henvalt.control_plane_update_sender_profile(text,jsonb)');
  IF v_oid IS NULL THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_RPC_MISSING'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position('v_connection_id uuid;' IN v_definition)>0 THEN
    RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_ALREADY_CONNECTION_SCOPED';
  END IF;

  v_patched := replace(
    v_definition,
    '  v_tenant henvalt.tenants%ROWTYPE;',
    '  v_tenant henvalt.tenants%ROWTYPE;'||E'\n  v_connection_id uuid;'
  );
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_VARIABLE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_old := E'  IF NOT FOUND THEN RETURN jsonb_build_object(''updated'',false,''reason'',''active_shop_connection_not_found''); END IF;';
  v_new := v_old||E'\n  SELECT sc.id INTO v_connection_id FROM henvalt.shopify_connections sc WHERE lower(sc.shop_domain)=v_shop AND sc.tenant_id=v_tenant.id AND sc.active IS TRUE;\n  IF v_connection_id IS NULL THEN RETURN jsonb_build_object(''updated'',false,''reason'',''active_shop_connection_not_found''); END IF;';
  v_patched := replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_CONNECTION_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_old := E'  UPDATE henvalt.tenants\n  SET settings=jsonb_set(COALESCE(settings,''{}''::jsonb),''{messaging_compliance}'',\n    COALESCE(settings->''messaging_compliance'',''{}''::jsonb)\n      || jsonb_build_object(''sender_profile'',v_profile,''sender_profile_complete'',true,''postal_address_present'',v_postal_present),true),\n    updated_at=now()\n  WHERE id=v_tenant.id;';
  v_new := E'  INSERT INTO henvalt.shopify_sender_profiles(tenant_id,shopify_connection_id,profile,complete,postal_address_present,confirmed_at,updated_at)\n  VALUES(v_tenant.id,v_connection_id,v_profile,true,v_postal_present,now(),now())\n  ON CONFLICT(shopify_connection_id) DO UPDATE SET\n    tenant_id=EXCLUDED.tenant_id,profile=EXCLUDED.profile,complete=true,\n    postal_address_present=EXCLUDED.postal_address_present,confirmed_at=now(),updated_at=now();';
  v_patched := replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_WRITE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_old := E'  UPDATE henvalt.messages m\n  SET body=regexp_replace(m.body,''<div data-henvalt-sender-footer=\\\"v1\\\".*?</div>'','''',''is'')\n  FROM henvalt.delivery_requests dr\n  WHERE dr.tenant_id=v_tenant.id AND dr.message_reference=m.id AND m.tenant_id=dr.tenant_id\n    AND dr.status=''PENDING'' AND dr.provider_claimed_at IS NULL;';
  v_new := E'  UPDATE henvalt.messages m\n  SET body=regexp_replace(m.body,''<div data-henvalt-sender-footer=\\\"v1\\\".*?</div>'','''',''is'')\n  FROM henvalt.delivery_requests dr\n  JOIN henvalt.recovery_interventions ri ON ri.id=dr.intervention_id AND ri.tenant_id=dr.tenant_id\n  WHERE dr.tenant_id=v_tenant.id AND dr.message_reference=m.id AND m.tenant_id=dr.tenant_id\n    AND ri.shopify_connection_id=v_connection_id\n    AND dr.status=''PENDING'' AND dr.provider_claimed_at IS NULL;';
  v_patched := replace(v_definition,v_old,v_new);
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_MESSAGE_SCOPE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_patched := replace(v_definition,
    E'    WHERE op.tenant_id=v_tenant.id\n      AND op.status=''INELIGIBLE''',
    E'    WHERE op.tenant_id=v_tenant.id\n      AND op.shopify_connection_id=v_connection_id\n      AND op.status=''INELIGIBLE''');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_OPPORTUNITY_SCOPE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_patched := replace(v_definition,
    E'        WHERE ri.tenant_id=op.tenant_id\n          AND ri.opportunity_id=op.id',
    E'        WHERE ri.tenant_id=op.tenant_id\n          AND ri.shopify_connection_id=v_connection_id\n          AND ri.opportunity_id=op.id');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_INTERVENTION_EXISTS_SCOPE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_patched := replace(v_definition,
    E'      WHERE ri.tenant_id=v_tenant.id\n        AND ri.opportunity_id=v_opportunity.id',
    E'      WHERE ri.tenant_id=v_tenant.id\n        AND ri.shopify_connection_id=v_connection_id\n        AND ri.opportunity_id=v_opportunity.id');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_INTERVENTION_SELECT_SCOPE_ANCHOR_MISMATCH'; END IF;
  v_definition := v_patched;

  v_patched := replace(v_definition,
    E'  VALUES(v_tenant.id,''merchant_sender_profile_confirmed'',''tenant'',v_tenant.id,''merchant'',v_shop,',
    E'  VALUES(v_tenant.id,''merchant_sender_profile_confirmed'',''shopify_connection'',v_connection_id,''merchant'',v_shop,');
  IF v_patched=v_definition THEN RAISE EXCEPTION 'SENDER_PROFILE_UPDATE_AUDIT_SCOPE_ANCHOR_MISMATCH'; END IF;

  EXECUTE v_patched;
END;
$patch$;

CREATE OR REPLACE FUNCTION henvalt.control_plane_get_sender_profile(p_shop_domain text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_shop text := lower(trim(p_shop_domain));
  v_connection_id uuid;
  v_tenant_id uuid;
  v_profile henvalt.shopify_sender_profiles%ROWTYPE;
BEGIN
  SELECT sc.id,sc.tenant_id INTO v_connection_id,v_tenant_id
  FROM henvalt.shopify_connections sc
  JOIN henvalt.tenants t ON t.id=sc.tenant_id
  WHERE lower(sc.shop_domain)=v_shop AND sc.active IS TRUE AND t.status='ACTIVE'
  LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('linked',false); END IF;

  SELECT * INTO v_profile FROM henvalt.shopify_sender_profiles sp
  WHERE sp.shopify_connection_id=v_connection_id AND sp.tenant_id=v_tenant_id;

  RETURN jsonb_build_object(
    'linked',true,
    'profile',COALESCE(v_profile.profile,'{}'::jsonb),
    'suggestion','{}'::jsonb,
    'complete',COALESCE(v_profile.complete,false),
    'postalAddressPresent',COALESCE(v_profile.postal_address_present,false)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.render_sender_identity_footer(p_tenant_id uuid,p_html text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'henvalt','pg_temp'
AS $function$
  SELECT COALESCE(p_html,'');
$function$;
REVOKE ALL ON FUNCTION henvalt.render_sender_identity_footer(uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION henvalt.messages_append_sender_identity_footer()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'henvalt','pg_temp'
AS $function$
DECLARE
  v_connection_id uuid;
BEGIN
  IF NEW.channel::text <> 'EMAIL' THEN RETURN NEW; END IF;
  SELECT ri.shopify_connection_id INTO v_connection_id
  FROM henvalt.recovery_interventions ri
  WHERE ri.id=NEW.intervention_id AND ri.tenant_id=NEW.tenant_id;
  IF v_connection_id IS NULL THEN
    RAISE EXCEPTION 'SENDER_PROFILE_CONNECTION_REQUIRED';
  END IF;
  NEW.body := henvalt.render_shopify_sender_identity_footer(v_connection_id,NEW.body);
  NEW.metadata := COALESCE(NEW.metadata,'{}'::jsonb);
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.control_plane_get_sender_profile(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION henvalt.control_plane_get_sender_profile(text) TO service_role;

COMMIT;
