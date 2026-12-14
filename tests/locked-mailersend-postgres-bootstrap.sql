-- Targeted real PostgreSQL guard fixture: extends the recovery fixture with
-- verified catalog columns and the real deployed envelope/render/egress functions.
-- Only Vault and auth are synthetic adapters. No external provider exists.
CREATE SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE SCHEMA auth;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT current_setting('request.jwt.claim.role',true) $$;
CREATE SCHEMA vault;
CREATE TABLE vault.secrets(id uuid PRIMARY KEY,secret text NOT NULL);
CREATE VIEW vault.decrypted_secrets AS SELECT id,secret AS decrypted_secret FROM vault.secrets;
ALTER TABLE henvalt.shopify_connections ADD COLUMN shop_domain text;
UPDATE henvalt.shopify_connections SET shop_domain=CASE id WHEN fixture.id(11) THEN 'fixture-a.myshopify.com' ELSE 'fixture-b.myshopify.com' END;
ALTER TABLE henvalt.opportunities ADD COLUMN metadata jsonb DEFAULT '{}', ADD COLUMN created_at timestamptz DEFAULT now();
ALTER TABLE henvalt.orders ADD COLUMN customer_id uuid, ADD COLUMN ordered_at timestamptz;
ALTER TABLE henvalt.checkouts ADD COLUMN session_reference text, ADD COLUMN customer_id uuid, ADD COLUMN created_at timestamptz DEFAULT now(), ADD COLUMN updated_at timestamptz DEFAULT now();
UPDATE henvalt.checkouts SET metadata=jsonb_build_object('shop_domain',CASE id WHEN fixture.id(31) THEN 'fixture-a.myshopify.com' ELSE 'fixture-b.myshopify.com' END);
UPDATE henvalt.opportunities SET metadata=jsonb_build_object('shop_domain',CASE tenant_id WHEN fixture.id(1) THEN 'fixture-a.myshopify.com' ELSE 'fixture-b.myshopify.com' END);
ALTER TABLE henvalt.canonical_events ADD COLUMN occurred_at timestamptz DEFAULT now(), ADD COLUMN payload jsonb DEFAULT '{}', ADD COLUMN metadata jsonb DEFAULT '{}', ADD COLUMN source text, ADD COLUMN session_reference text, ADD COLUMN event_type text;
CREATE TABLE henvalt.session_aliases(tenant_id uuid,alias_reference text,session_reference text);
CREATE TABLE henvalt.recovery_interventions(id uuid PRIMARY KEY,tenant_id uuid,shopify_connection_id uuid,sequence_id uuid,opportunity_id uuid,status text,delivery_frozen_at timestamptz);
CREATE TABLE henvalt.messages(id uuid PRIMARY KEY,tenant_id uuid,intervention_id uuid,recipient text,subject text,body text,metadata jsonb);
CREATE TABLE henvalt.delivery_requests(id uuid PRIMARY KEY,tenant_id uuid,shopify_connection_id uuid,intervention_id uuid,recovery_id uuid,opportunity_id uuid,message_reference uuid,channel text,delivery_mode text,recipient_reference text,status text,provider text,provider_claimed_at timestamptz,provider_egress_started_at timestamptz,generation_number int,updated_at timestamptz DEFAULT now());
CREATE TABLE henvalt.provider_configs(id uuid PRIMARY KEY,tenant_id uuid,channel text,provider text,credentials_secret_ref text,configuration jsonb,active boolean);
CREATE TABLE henvalt.sending_identities(id uuid PRIMARY KEY,tenant_id uuid,channel text,delivery_mode text,provider text,sender_reference text,provider_config_id uuid,active boolean,metadata jsonb,created_at timestamptz DEFAULT now(),updated_at timestamptz DEFAULT now());
CREATE TABLE henvalt.customer_conversations(tenant_id uuid,delivery_request_id uuid,status text,reply_token_hash text);
CREATE TABLE henvalt.billing_accounts(tenant_id uuid PRIMARY KEY,status text,test_mode boolean,activated_at timestamptz,currency char(3),usage_cap_amount numeric,monthly_email_limit int);
CREATE TABLE henvalt.billing_measurements(tenant_id uuid,currency char(3),status text,henvalt_fee numeric,created_at timestamptz);
CREATE TABLE henvalt.email_usage_measurements(tenant_id uuid,created_at timestamptz);
CREATE TABLE henvalt.email_usage_reservations(tenant_id uuid,delivery_request_id uuid,status text);
CREATE TABLE henvalt.background_jobs(id uuid PRIMARY KEY,tenant_id uuid,job_type text,status text,locked_by text,locked_at timestamptz,payload jsonb);
CREATE TABLE henvalt.delivery_retry_jobs(tenant_id uuid,intervention_id uuid,delivery_request_id uuid,job_id uuid);
CREATE OR REPLACE FUNCTION henvalt.render_email_plain_text(p_html text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE PARALLEL SAFE
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
  SELECT NULLIF(btrim(
    regexp_replace(
      regexp_replace(
        regexp_replace(
          regexp_replace(
            regexp_replace(
              regexp_replace(
                regexp_replace(
                  regexp_replace(
                    regexp_replace(
                      regexp_replace(
                        COALESCE(p_html,''),
                        '(?is)<(script|style|head)[^>]*>.*?</\1>', ' ', 'g'
                      ),
                      '(?i)<br\s*/?>|</(p|div|tr|td|h[1-6])>', E'\n', 'g'
                    ),
                    '(?s)<[^>]*>', ' ', 'g'
                  ),
                  '&nbsp;|&#160;', ' ', 'gi'
                ),
                '&amp;', '&', 'gi'
              ),
              '&lt;', '<', 'gi'
            ),
            '&gt;', '>', 'gi'
          ),
          '&quot;|&#34;', '"', 'gi'
        ),
        '&#39;|&#x27;', '''', 'gi'
      ),
      '(?i)https?://[^[:space:]<>"]+|\b[a-z0-9.-]+\.supabase\.co\b|\bn8n\.henvalt\.com\b|/webhook/[^[:space:]<>"]*',
      '', 'g'
    )
  ),'')
$function$;
CREATE OR REPLACE FUNCTION henvalt.render_sender_identity_footer(p_tenant_id uuid, p_html text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE v_profile jsonb; v_lines text; v_html text; v_contact text; v_website text;
BEGIN
  v_html:=COALESCE(p_html,'');
  IF position('data-henvalt-sender-footer="v1"' in v_html)>0 THEN RETURN v_html; END IF;
  SELECT settings->'messaging_compliance'->'sender_profile' INTO v_profile
  FROM henvalt.tenants
  WHERE id=p_tenant_id AND COALESCE((settings->'messaging_compliance'->>'sender_profile_complete')::boolean,false) IS TRUE;
  IF v_profile IS NULL OR jsonb_typeof(v_profile)<>'object' THEN RETURN v_html; END IF;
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
  IF position('</body>' in lower(v_html))>0 THEN RETURN regexp_replace(v_html,'</body>',v_lines||'</body>','i'); END IF;
  RETURN v_html||v_lines;
END;
$function$;
CREATE OR REPLACE FUNCTION henvalt.browse_opportunity_advanced(p_tenant_id uuid, p_session_reference text, p_source_event_id uuid, p_fallback_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
  WITH source_event AS (
    SELECT e.occurred_at, e.payload, e.metadata
    FROM henvalt.canonical_events e
    WHERE e.tenant_id = p_tenant_id
      AND e.id = p_source_event_id
    LIMIT 1
  ),
  boundary AS (
    SELECT COALESCE((SELECT occurred_at FROM source_event), p_fallback_at) AS occurred_at
  )
  SELECT p_tenant_id IS NULL
    OR NULLIF(btrim(p_session_reference), '') IS NULL
    OR NOT COALESCE(
      (
        SELECT
          e.payload->>'analytics_consent' = 'true'
          AND e.metadata->>'analytics_processing_allowed' = 'true'
          AND e.metadata->>'marketing_allowed' = 'true'
        FROM source_event e
      ),
      false
    )
    OR EXISTS (
      SELECT 1
      FROM henvalt.canonical_events later
      CROSS JOIN boundary b
      WHERE later.tenant_id = p_tenant_id
        AND later.source = 'SHOPIFY_WEB_PIXEL'
        AND later.session_reference = p_session_reference
        AND later.occurred_at > COALESCE(b.occurred_at, '-infinity'::timestamptz)
        AND upper(later.event_type) IN ('PRODUCT_ADDED_TO_CART', 'CHECKOUT_STARTED')
    )
    OR EXISTS (
      SELECT 1
      FROM henvalt.checkouts ck
      CROSS JOIN boundary b
      WHERE ck.tenant_id = p_tenant_id
        AND (
          ck.session_reference = p_session_reference
          OR EXISTS (
            SELECT 1
            FROM henvalt.session_aliases sa
            WHERE sa.tenant_id = ck.tenant_id
              AND sa.alias_reference = ck.metadata->>'cart_token'
              AND sa.session_reference = p_session_reference
          )
        )
        AND greatest(ck.created_at, ck.updated_at) >= COALESCE(b.occurred_at, '-infinity'::timestamptz)
    );
$function$;
CREATE OR REPLACE FUNCTION henvalt.assert_mailersend_delivery_envelope(p_tenant_id uuid, p_delivery_request_id uuid, p_to text, p_from_email text, p_from_name text, p_reply_to text, p_subject text, p_html_body text, p_text_body text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
  WITH selected_identity AS (
    SELECT
      dr.recipient_reference,
      si.sender_reference,
      si.metadata,
      pc.configuration,
      t.settings AS tenant_settings,
      m.recipient AS message_recipient,
      m.subject AS message_subject,
      m.body AS message_body
    FROM henvalt.delivery_requests dr
    JOIN henvalt.sending_identities si
      ON si.tenant_id = dr.tenant_id
     AND si.channel = dr.channel
     AND si.delivery_mode = dr.delivery_mode
     AND si.active IS TRUE
    JOIN henvalt.provider_configs pc
      ON pc.id = si.provider_config_id
     AND pc.tenant_id = dr.tenant_id
     AND pc.channel = dr.channel
     AND pc.active IS TRUE
     AND lower(pc.provider) = lower(si.provider)
    JOIN henvalt.messages m
      ON m.id = dr.message_reference
     AND m.tenant_id = dr.tenant_id
     AND m.intervention_id = dr.intervention_id
    JOIN henvalt.opportunities o
      ON o.id = dr.opportunity_id
     AND o.tenant_id = dr.tenant_id
    JOIN henvalt.customers c
      ON c.id = o.customer_id
     AND c.tenant_id = o.tenant_id
    JOIN henvalt.recovery_interventions ri
      ON ri.id = dr.intervention_id
     AND ri.tenant_id = dr.tenant_id
     AND ri.opportunity_id = o.id
    JOIN henvalt.recovery_sequences rs
      ON rs.id = dr.recovery_id
     AND rs.tenant_id = dr.tenant_id
     AND rs.opportunity_id = o.id
    LEFT JOIN henvalt.checkouts ck
      ON ck.id = o.checkout_id
     AND ck.tenant_id = o.tenant_id
    JOIN henvalt.tenants t
      ON t.id = dr.tenant_id
     AND t.status = 'ACTIVE'
    WHERE dr.id = p_delivery_request_id
      AND dr.tenant_id = p_tenant_id
      AND dr.status = 'UNKNOWN'
      AND dr.provider_claimed_at IS NOT NULL
      AND dr.channel = 'EMAIL'
      AND lower(COALESCE(dr.provider, '')) = 'mailersend'
      AND lower(si.provider) = 'mailersend'
      AND pc.configuration->>'credential_validated' = 'true'
      AND NULLIF(btrim(pc.configuration->>'verified_domain'), '') IS NOT NULL
      AND o.status = 'ELIGIBLE'
      AND c.email_consent IS TRUE
      AND lower(COALESCE(c.email, '')) = lower(dr.recipient_reference)
      AND COALESCE(
        (henvalt.evaluate_opportunity_communication_eligibility(dr.tenant_id, o.id)->>'allowed')::boolean,
        false
      )
      AND ri.status = 'SENDING'
      AND rs.status IN ('SCHEDULED', 'ACTIVE')
      AND (
        o.opportunity_type::text IN ('BROWSE_ABANDONMENT', 'ABANDONED_CART')
        OR (o.checkout_id IS NOT NULL AND ck.id IS NOT NULL)
      )
      AND EXISTS (
        SELECT 1
        FROM henvalt.shopify_connections sc
        WHERE sc.tenant_id = o.tenant_id
          AND sc.active IS TRUE
          AND lower(sc.shop_domain) = lower(COALESCE(
            o.metadata->>'shop_domain',
            ck.metadata->>'shop_domain',
            ''
          ))
      )
      AND (
        CASE o.opportunity_type::text
          WHEN 'BROWSE_ABANDONMENT' THEN
            NOT henvalt.browse_opportunity_advanced(
              o.tenant_id,
              o.metadata->>'session_reference',
              o.source_event_id,
              NULLIF(o.metadata->>'last_activity_at', '')::timestamptz
            )
          WHEN 'ABANDONED_CART' THEN
            o.customer_id IS NOT NULL
            AND NOT EXISTS (
              SELECT 1
              FROM henvalt.checkouts cart_checkout
              WHERE cart_checkout.tenant_id = o.tenant_id
                AND cart_checkout.customer_id = o.customer_id
                AND cart_checkout.updated_at >= COALESCE(
                  NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                  o.created_at
                )
                AND NULLIF(o.metadata->>'cart_token', '') IS NOT NULL
                AND cart_checkout.metadata->>'cart_token' = o.metadata->>'cart_token'
            )
          ELSE true
        END
      )
      AND NOT EXISTS (
        SELECT 1
        FROM henvalt.orders ord
        WHERE ord.tenant_id = o.tenant_id
          AND ord.cancelled_at IS NULL
          AND lower(COALESCE(ord.financial_status, '')) = 'paid'
          AND (
            (
              o.opportunity_type::text = 'ABANDONED_CART'
              AND ord.customer_id = o.customer_id
              AND ord.ordered_at >= COALESCE(
                NULLIF(o.metadata->>'last_activity_at', '')::timestamptz,
                o.created_at
              )
            )
            OR (
              o.opportunity_type::text = 'BROWSE_ABANDONMENT'
              AND ord.customer_id = o.customer_id
              AND ord.ordered_at >= o.created_at
            )
            OR (
              o.opportunity_type::text NOT IN ('ABANDONED_CART', 'BROWSE_ABANDONMENT')
              AND ord.checkout_id = o.checkout_id
            )
          )
      )
      AND NOT EXISTS (
        SELECT 1
        FROM henvalt.email_suppressions es
        WHERE es.tenant_id = o.tenant_id
          AND es.active IS TRUE
          AND (es.customer_id = c.id OR lower(es.email_normalized) = lower(dr.recipient_reference))
      )
      AND (
        lower(split_part(si.sender_reference, '@', 2)) = lower(pc.configuration->>'verified_domain')
        OR lower(split_part(si.sender_reference, '@', 2)) LIKE '%.' || lower(pc.configuration->>'verified_domain')
      )
    ORDER BY si.updated_at DESC NULLS LAST, si.created_at DESC
    LIMIT 1
  )
  SELECT COALESCE(
    EXISTS (
      SELECT 1
      FROM selected_identity s
      WHERE lower(COALESCE(s.recipient_reference, '')) = lower(COALESCE(p_to, ''))
        AND lower(COALESCE(s.message_recipient, '')) = lower(COALESCE(p_to, ''))
        AND lower(COALESCE(s.sender_reference, '')) = lower(COALESCE(p_from_email, ''))
        AND COALESCE(
          NULLIF(CASE
            WHEN COALESCE((s.tenant_settings #>> '{messaging_compliance,sender_profile,merchant_confirmed}')::boolean, false)
            THEN s.tenant_settings #>> '{messaging_compliance,sender_profile,legal_business_name}'
          END, ''),
          NULLIF(s.tenant_settings #>> '{messaging_compliance,sender_profile_suggestion,shop_name}', ''),
          NULLIF(s.metadata->>'from_name', ''),
          'HENVALT'
        ) = COALESCE(p_from_name, '')
        AND (
          lower(COALESCE(NULLIF(s.metadata->>'reply_to', ''), s.sender_reference, '')) =
            lower(COALESCE(p_reply_to, ''))
          OR EXISTS (
            SELECT 1
            FROM henvalt.customer_conversations cc
            WHERE cc.tenant_id = p_tenant_id
              AND cc.delivery_request_id = p_delivery_request_id
              AND cc.status NOT IN ('OPTED_OUT', 'CLOSED')
              AND p_reply_to ~* '^reply\+[0-9a-f]{64}@inbound\.henvalt\.com$'
              AND cc.reply_token_hash = encode(
                extensions.digest(
                  convert_to(
                    substring(p_reply_to FROM '(?i)^reply\+([0-9a-f]{64})@inbound\.henvalt\.com$'),
                    'UTF8'
                  ),
                  'sha256'
                ),
                'hex'
              )
          )
        )
        AND s.message_subject = p_subject
        AND henvalt.render_sender_identity_footer(p_tenant_id, s.message_body) = p_html_body
        AND henvalt.render_email_plain_text(
          henvalt.render_sender_identity_footer(p_tenant_id, s.message_body)
        ) = p_text_body
    ),
    false
  );
$function$;
CREATE OR REPLACE FUNCTION henvalt.mark_mailersend_provider_egress_started(p_tenant_id uuid, p_delivery_request_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'auth', 'pg_temp'
AS $function$
DECLARE
  v_intervention_id uuid;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_request henvalt.delivery_requests%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_ROLE_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_tenant_id IS NULL OR p_delivery_request_id IS NULL THEN
    RAISE EXCEPTION 'DELIVERY_EGRESS_IDENTITY_REQUIRED' USING ERRCODE='22023';
  END IF;

  -- Resolve the parent without locking the child. Every lifecycle writer then
  -- takes the canonical parent -> request lock order.
  SELECT dr.intervention_id INTO v_intervention_id
    FROM henvalt.delivery_requests dr
   WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  SELECT * INTO v_intervention
    FROM henvalt.recovery_interventions ri
   WHERE ri.id=v_intervention_id AND ri.tenant_id=p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_FOUND'; END IF;

  SELECT * INTO v_request
    FROM henvalt.delivery_requests dr
   WHERE dr.id=p_delivery_request_id AND dr.tenant_id=p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_FOUND'; END IF;

  IF v_intervention.status <> 'SENDING'
     OR v_intervention.delivery_frozen_at IS NOT NULL THEN
    RAISE EXCEPTION 'DELIVERY_INTERVENTION_NOT_SENDABLE';
  END IF;
  IF v_request.status <> 'UNKNOWN'
     OR v_request.provider_claimed_at IS NULL
     OR v_request.channel <> 'EMAIL'
     OR lower(COALESCE(v_request.provider,'')) <> 'mailersend' THEN
    RAISE EXCEPTION 'DELIVERY_REQUEST_NOT_EGRESS_READY';
  END IF;
  IF EXISTS (
    SELECT 1 FROM henvalt.delivery_requests newer
     WHERE newer.tenant_id=p_tenant_id
       AND newer.intervention_id=v_intervention_id
       AND newer.generation_number > v_request.generation_number
  ) THEN
    RAISE EXCEPTION 'STALE_DELIVERY_GENERATION';
  END IF;
  IF v_request.provider_egress_started_at IS NOT NULL THEN
    RAISE EXCEPTION 'DELIVERY_PROVIDER_EGRESS_ALREADY_STARTED';
  END IF;

  -- Recheck the global default-deny interlock after all row locks and as close
  -- as possible to the HTTP request. This shares the control-row lock with the
  -- operator setter, so closing the gate serializes with this boundary.
  PERFORM henvalt.assert_provider_sending_enabled();

  UPDATE henvalt.delivery_requests
     SET provider_egress_started_at=clock_timestamp(),
         updated_at=clock_timestamp()
   WHERE id=p_delivery_request_id
     AND tenant_id=p_tenant_id
     AND status='UNKNOWN'
     AND provider_claimed_at IS NOT NULL
     AND provider_egress_started_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'DELIVERY_EGRESS_COMPARE_AND_SET_LOST'; END IF;

  RETURN true;
END;
$function$;

-- The sequence is created by the actual integrated RPC, not preseeded.
SELECT henvalt.create_recovery_sequence(fixture.id(51));
INSERT INTO henvalt.recovery_interventions
 SELECT fixture.id(81),tenant_id,shopify_connection_id,id,opportunity_id,'SENDING',NULL
 FROM henvalt.recovery_sequences WHERE opportunity_id=fixture.id(51);
INSERT INTO henvalt.messages VALUES(fixture.id(82),fixture.id(1),fixture.id(81),'a@example.invalid','Fixture recovery','<p>Fixture recovery</p>','{}');
INSERT INTO henvalt.delivery_requests(id,tenant_id,shopify_connection_id,intervention_id,recovery_id,opportunity_id,message_reference,channel,delivery_mode,recipient_reference,status,provider,provider_claimed_at,generation_number)
 SELECT fixture.id(83),tenant_id,shopify_connection_id,fixture.id(81),id,opportunity_id,fixture.id(82),'EMAIL','HENVALT_MANAGED','a@example.invalid','UNKNOWN','mailersend',clock_timestamp(),1
 FROM henvalt.recovery_sequences WHERE opportunity_id=fixture.id(51);
INSERT INTO vault.secrets VALUES(fixture.id(84),'synthetic-token-1234567890');
INSERT INTO henvalt.provider_configs VALUES(fixture.id(85),fixture.id(1),'EMAIL','mailersend',fixture.id(84)::text,'{"credential_validated":"true","verified_domain":"example.invalid"}',true);
INSERT INTO henvalt.sending_identities(id,tenant_id,channel,delivery_mode,provider,sender_reference,provider_config_id,active,metadata)
 VALUES(fixture.id(86),fixture.id(1),'EMAIL','HENVALT_MANAGED','mailersend','recovery@example.invalid',fixture.id(85),true,'{"from_name":"Fixture sender"}');
INSERT INTO henvalt.billing_accounts VALUES(fixture.id(1),'ACTIVE',true,now(),'USD',1000,20);
INSERT INTO henvalt.email_usage_reservations VALUES(fixture.id(1),fixture.id(83),'RESERVED');
