-- Restored from the live production and staging catalogs after exact definition,

-- signature, owner, SECURITY DEFINER, search_path, and ACL parity checks on 2026-12-21.

-- These legacy functions were present in both databases but absent from tracked migrations.

-- Candidate only: apply after the PR #37/#64/#65/#66 chain and a complete schema replay.

-- Catalog hashes are asserted by tests/legacy-rpc-source.test.mjs and

-- tests/legacy-rpc-source-acceptance.sql in disposable PostgreSQL.

BEGIN;

CREATE OR REPLACE FUNCTION henvalt.upsert_customer(p_tenant_id uuid, p_shopify_customer_id text, p_email text, p_phone text, p_first_name text, p_last_name text, p_email_consent boolean DEFAULT NULL::boolean, p_whatsapp_consent boolean DEFAULT NULL::boolean, p_sms_consent boolean DEFAULT NULL::boolean, p_metadata jsonb DEFAULT '{}'::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public'
AS $function$
                                                                                                                                                                                                                                                                                                                                                                                      DECLARE
                                                                                                                                                                                                                                                                                                                                                                                        v_customer_id uuid;
                                                                                                                                                                                                                                                                                                                                                                                        BEGIN

                                                                                                                                                                                                                                                                                                                                                                                          SELECT id
                                                                                                                                                                                                                                                                                                                                                                                            INTO v_customer_id
                                                                                                                                                                                                                                                                                                                                                                                              FROM henvalt.customers
                                                                                                                                                                                                                                                                                                                                                                                                WHERE tenant_id = p_tenant_id
                                                                                                                                                                                                                                                                                                                                                                                                    AND (
                                                                                                                                                                                                                                                                                                                                                                                                          (
                                                                                                                                                                                                                                                                                                                                                                                                                  p_shopify_customer_id IS NOT NULL
                                                                                                                                                                                                                                                                                                                                                                                                                          AND shopify_customer_id = p_shopify_customer_id
                                                                                                                                                                                                                                                                                                                                                                                                                                )
                                                                                                                                                                                                                                                                                                                                                                                                                                      OR (
                                                                                                                                                                                                                                                                                                                                                                                                                                              p_shopify_customer_id IS NULL
                                                                                                                                                                                                                                                                                                                                                                                                                                                      AND p_email IS NOT NULL
                                                                                                                                                                                                                                                                                                                                                                                                                                                              AND lower(email) = lower(p_email)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                    )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                        )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                          ORDER BY created_at ASC
                                                                                                                                                                                                                                                                                                                                                                                                                                                                            LIMIT 1;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                              IF v_customer_id IS NULL THEN

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  INSERT INTO henvalt.customers (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        tenant_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              shopify_customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    email,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          phone,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                first_name,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      last_name,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            email_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  whatsapp_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        sms_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              metadata
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      VALUES (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            p_tenant_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  p_shopify_customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        p_email,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              p_phone,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    p_first_name,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          p_last_name,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                p_email_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      p_whatsapp_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            p_sms_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  COALESCE(p_metadata, '{}'::jsonb)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          RETURNING id INTO v_customer_id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            ELSE

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                UPDATE henvalt.customers
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    SET
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          shopify_customer_id = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  shopify_customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          p_shopify_customer_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      email = COALESCE(p_email, email),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            phone = COALESCE(p_phone, phone),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  first_name = COALESCE(p_first_name, first_name),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        last_name = COALESCE(p_last_name, last_name),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              email_consent = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      p_email_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              email_consent
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          whatsapp_consent = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  p_whatsapp_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          whatsapp_consent
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      sms_consent = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              p_sms_consent,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      sms_consent
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  metadata = COALESCE(metadata, '{}'::jsonb)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          || COALESCE(p_metadata, '{}'::jsonb),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                updated_at = now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    WHERE id = v_customer_id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        RETURN v_customer_id;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        END;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        $function$;

CREATE OR REPLACE FUNCTION henvalt.upsert_checkout(p_tenant_id uuid, p_shopify_checkout_id text, p_customer_id uuid, p_checkout_token text, p_session_reference text, p_email text, p_total_value numeric, p_currency character, p_status text, p_metadata jsonb DEFAULT '{}'::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public'
AS $function$
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            DECLARE
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              v_checkout_id uuid;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              BEGIN

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                INSERT INTO henvalt.checkouts (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    tenant_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        shopify_checkout_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                checkout_token,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    session_reference,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        email,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            total_value,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                currency,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    status,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        metadata
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            VALUES (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                p_tenant_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    p_shopify_checkout_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        p_customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            p_checkout_token,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                p_session_reference,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    p_email,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        p_total_value,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            p_currency,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                p_status,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    COALESCE(p_metadata, '{}'::jsonb)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        ON CONFLICT (tenant_id, shopify_checkout_id)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          DO UPDATE SET
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              customer_id = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    EXCLUDED.customer_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          henvalt.checkouts.customer_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  checkout_token = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        EXCLUDED.checkout_token,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              henvalt.checkouts.checkout_token
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      session_reference = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            EXCLUDED.session_reference,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  henvalt.checkouts.session_reference
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          email = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                EXCLUDED.email,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      henvalt.checkouts.email
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              total_value = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    EXCLUDED.total_value,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          henvalt.checkouts.total_value
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  currency = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        EXCLUDED.currency,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              henvalt.checkouts.currency
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      status = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            EXCLUDED.status,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  henvalt.checkouts.status
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          metadata = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                henvalt.checkouts.metadata,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      '{}'::jsonb
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          ) || COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                EXCLUDED.metadata,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      '{}'::jsonb
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              updated_at = now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                RETURNING id INTO v_checkout_id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  RETURN v_checkout_id;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  END;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  $function$;

CREATE OR REPLACE FUNCTION henvalt.create_opportunity_idempotent(p_tenant_id uuid, p_source_event_id uuid, p_customer_id uuid, p_checkout_id uuid, p_opportunity_type henvalt.opportunity_type, p_value_at_risk numeric, p_currency character, p_confidence_score numeric, p_idempotency_key text, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_correlation_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(opportunity_id uuid, is_duplicate boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public', 'pg_temp'
AS $function$
DECLARE
  v_existing henvalt.opportunities%ROWTYPE;
  v_active_cycle_id uuid;
  v_customer_exists boolean;
  v_checkout_exists boolean;
  v_has_delivery boolean;
  v_has_sent_intervention boolean;
  v_correlation uuid;
BEGIN
  IF p_tenant_id IS NULL OR p_customer_id IS NULL OR p_checkout_id IS NULL
     OR p_idempotency_key IS NULL OR btrim(p_idempotency_key)='' THEN
    RAISE EXCEPTION 'Tenant, customer, checkout and idempotency key are required';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_tenant_id::text || ':' || p_idempotency_key,0));
  SELECT EXISTS(SELECT 1 FROM henvalt.customers c WHERE c.id=p_customer_id AND c.tenant_id=p_tenant_id) INTO v_customer_exists;
  IF NOT v_customer_exists THEN RAISE EXCEPTION 'Customer does not belong to tenant'; END IF;
  SELECT EXISTS(SELECT 1 FROM henvalt.checkouts ck WHERE ck.id=p_checkout_id AND ck.tenant_id=p_tenant_id) INTO v_checkout_exists;
  IF NOT v_checkout_exists THEN RAISE EXCEPTION 'Checkout does not belong to tenant'; END IF;

  SELECT * INTO v_existing FROM henvalt.opportunities o
   WHERE o.tenant_id=p_tenant_id AND o.idempotency_key=p_idempotency_key FOR UPDATE;

  IF FOUND THEN
    IF v_existing.checkout_id IS DISTINCT FROM p_checkout_id THEN
      RAISE EXCEPTION 'Idempotency identity conflict: checkout changed for existing opportunity %',v_existing.id;
    END IF;

    -- A closed legacy checkout opportunity must not absorb a later abandonment cycle.
    -- If the recovery worker has already created the current cycle, return that cycle
    -- instead of the historical opportunity. The worker remains the sole creator of
    -- new cycles after the inactivity window.
    IF v_existing.opportunity_type='ABANDONED_CHECKOUT'
       AND v_existing.status IN ('CLOSED','SUPPRESSED','RECOVERED','EXPIRED') THEN
      SELECT o.id INTO v_active_cycle_id
      FROM henvalt.opportunities o
      WHERE o.tenant_id=p_tenant_id
        AND o.checkout_id=p_checkout_id
        AND o.opportunity_type='ABANDONED_CHECKOUT'
        AND o.status IN ('DETECTED','ELIGIBLE')
        AND o.idempotency_key LIKE 'checkout-cycle:%'
        AND NOT EXISTS (
          SELECT 1 FROM henvalt.recovery_sequences rs
          WHERE rs.tenant_id=o.tenant_id AND rs.opportunity_id=o.id
        )
        AND NOT EXISTS (
          SELECT 1 FROM henvalt.recovery_interventions ri
          WHERE ri.tenant_id=o.tenant_id AND ri.opportunity_id=o.id
        )
      ORDER BY o.updated_at DESC,o.created_at DESC
      LIMIT 1
      FOR UPDATE;

      IF v_active_cycle_id IS NOT NULL THEN
        opportunity_id:=v_active_cycle_id;
        is_duplicate:=true;
        RETURN NEXT;
        RETURN;
      END IF;
    END IF;

    SELECT EXISTS(SELECT 1 FROM henvalt.delivery_requests dr
      WHERE dr.tenant_id=p_tenant_id AND dr.opportunity_id=v_existing.id) INTO v_has_delivery;
    SELECT EXISTS(SELECT 1 FROM henvalt.recovery_interventions ri
      WHERE ri.tenant_id=p_tenant_id AND ri.opportunity_id=v_existing.id
      AND (ri.sent_at IS NOT NULL OR ri.delivered_at IS NOT NULL OR ri.status IN ('SENDING','SENT','DELIVERED')))
      INTO v_has_sent_intervention;
    IF v_has_delivery OR v_has_sent_intervention THEN
      IF v_existing.customer_id IS DISTINCT FROM p_customer_id THEN
        RAISE EXCEPTION 'Recipient identity conflict: opportunity % has delivery history; manual review required',v_existing.id;
      END IF;
      opportunity_id:=v_existing.id; is_duplicate:=true; RETURN NEXT; RETURN;
    END IF;
    UPDATE henvalt.opportunities o
       SET customer_id=p_customer_id,
           value_at_risk=COALESCE(p_value_at_risk,o.value_at_risk),
           currency=COALESCE(p_currency,o.currency),
           confidence_score=COALESCE(p_confidence_score,o.confidence_score),
           expires_at=COALESCE(p_expires_at,o.expires_at),
           correlation_id=COALESCE(p_correlation_id,o.correlation_id),
           updated_at=now()
     WHERE o.id=v_existing.id AND o.tenant_id=p_tenant_id;
    opportunity_id:=v_existing.id; is_duplicate:=true; RETURN NEXT; RETURN;
  END IF;

  v_correlation:=COALESCE(p_correlation_id,gen_random_uuid());
  INSERT INTO henvalt.opportunities(
    tenant_id,customer_id,checkout_id,source_event_id,opportunity_type,status,
    value_at_risk,currency,confidence_score,idempotency_key,correlation_id,expires_at
  ) VALUES (
    p_tenant_id,p_customer_id,p_checkout_id,p_source_event_id,p_opportunity_type,'DETECTED',
    p_value_at_risk,p_currency,p_confidence_score,p_idempotency_key,v_correlation,p_expires_at
  ) RETURNING id INTO opportunity_id;
  is_duplicate:=false; RETURN NEXT;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.get_recovery_flow_delay(p_tenant_id uuid, p_opportunity_type text)
 RETURNS integer
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
declare
  v_event_type text;
  v_default integer;
  v_raw text;
  v_delay integer;
begin
  v_event_type := case upper(coalesce(p_opportunity_type, ''))
    when 'PAYMENT_FAILURE' then 'payment_failure'
    when 'PAYMENT_DECLINED' then 'payment_failure'
    when 'ABANDONED_CART' then 'abandoned_cart'
    when 'ABANDONED_CHECKOUT' then 'abandoned_checkout'
    when 'BROWSE_ABANDONMENT' then 'browse_abandonment'
    else null
  end;

  if v_event_type is null or p_tenant_id is null then
    return null;
  end if;

  v_default := case when v_event_type = 'payment_failure' then 30 else 60 end;

  select f->>'delayMinutes'
    into v_raw
  from henvalt.tenants t
  cross join lateral jsonb_array_elements(
    case
      when jsonb_typeof(t.settings #> '{henvalt_app,recovery,flows}') = 'array'
        then t.settings #> '{henvalt_app,recovery,flows}'
      else '[]'::jsonb
    end
  ) f
  where t.id = p_tenant_id
    and f->>'eventType' = v_event_type
  limit 1;

  if v_raw is null or v_raw !~ '^[0-9]{1,5}$' then
    return v_default;
  end if;

  v_delay := v_raw::integer;
  if v_delay < 5 or v_delay > 10080 then
    return v_default;
  end if;

  return v_delay;
end;
$function$;

CREATE OR REPLACE FUNCTION henvalt.defer_payment_webhook_reconciliation(p_webhook_id uuid, p_error text DEFAULT 'payment_order_not_projected_or_not_linkable'::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_updated integer;
BEGIN
  IF p_webhook_id IS NULL THEN
    RAISE EXCEPTION 'WEBHOOK_ID_REQUIRED' USING ERRCODE = '22023';
  END IF;

  UPDATE henvalt.webhook_events w
     SET processing_status = 'FAILED',
         processed_at = now(),
         metadata = COALESCE(w.metadata, '{}'::jsonb)
           || jsonb_build_object(
             'payment_reconciliation_pending', true,
             'payment_reconciliation_attempts', 0,
             'payment_reconciliation_next_at', now() + interval '1 minute',
             'payment_reconciliation_queued_at', now(),
             'payment_reconciliation_error', left(COALESCE(p_error, 'order_projection_pending'), 500)
           )
   WHERE w.id = p_webhook_id
     AND w.topic = 'order_transactions/create'
     AND w.processing_status <> 'PROCESSED'
     AND lower(COALESCE(w.payload->>'status','')) IN ('failure','failed','error','declined')
     AND lower(COALESCE(w.payload->>'kind','')) IN ('authorization','sale')
     AND lower(COALESCE(w.payload->>'test','false')) <> 'true'
     AND NULLIF(w.payload->>'id','') IS NOT NULL
     AND NULLIF(w.payload->>'order_id','') IS NOT NULL
     AND COALESCE(NULLIF(w.payload->>'amount','')::numeric, 0) > 0;

  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated <> 1 THEN
    RAISE EXCEPTION 'PAYMENT_WEBHOOK_NOT_ELIGIBLE_FOR_DEFERRED_RECONCILIATION'
      USING ERRCODE = '22023';
  END IF;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.create_intervention(p_recovery_id uuid, p_channel henvalt.channel_type, p_step_number integer, p_scheduled_at timestamp with time zone, p_template_reference text, p_recipient_reference text, p_idempotency_key text, p_correlation_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_recovery henvalt.recovery_sequences%ROWTYPE;
  v_intervention henvalt.recovery_interventions%ROWTYPE;
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_intervention_id uuid;
  v_correlation uuid;
  v_job_type text:='execute_intervention';
  v_job_payload jsonb;
  v_reactivated boolean:=false;
BEGIN
  SELECT * INTO v_recovery
  FROM henvalt.recovery_sequences
  WHERE id=p_recovery_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Recovery sequence not found: %',p_recovery_id; END IF;
  IF v_recovery.status NOT IN ('SCHEDULED','ACTIVE') THEN
    RAISE EXCEPTION 'Recovery is not accepting interventions: %',v_recovery.status;
  END IF;

  SELECT * INTO v_opportunity
  FROM henvalt.opportunities
  WHERE id=v_recovery.opportunity_id
    AND tenant_id=v_recovery.tenant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Recovery opportunity missing'; END IF;
  IF p_idempotency_key IS NULL OR btrim(p_idempotency_key)='' THEN
    RAISE EXCEPTION 'Intervention idempotency key is required';
  END IF;
  v_correlation:=COALESCE(p_correlation_id,v_recovery.id);

  SELECT * INTO v_intervention
  FROM henvalt.recovery_interventions
  WHERE tenant_id=v_recovery.tenant_id AND idempotency_key=p_idempotency_key
  FOR UPDATE;

  IF FOUND THEN
    -- A previously skipped intervention may be safely retried only when the
    -- current opportunity is eligible and no message or provider request exists.
    IF v_intervention.status='SKIPPED'
       AND v_intervention.sent_at IS NULL
       AND v_intervention.delivered_at IS NULL
       AND NOT EXISTS (
         SELECT 1 FROM henvalt.delivery_requests dr
         WHERE dr.tenant_id=v_intervention.tenant_id
           AND dr.intervention_id=v_intervention.id
       )
       AND NOT EXISTS (
         SELECT 1 FROM henvalt.messages m
         WHERE m.tenant_id=v_intervention.tenant_id
           AND m.intervention_id=v_intervention.id
       )
    THEN
      SELECT * INTO v_opportunity
      FROM henvalt.opportunities
      WHERE id=v_recovery.opportunity_id
        AND tenant_id=v_recovery.tenant_id
      FOR UPDATE;

      IF FOUND AND v_opportunity.status='ELIGIBLE' THEN
        UPDATE henvalt.recovery_interventions
        SET status=CASE
              WHEN p_scheduled_at IS NULL OR p_scheduled_at<=now()
                THEN 'READY'::henvalt.intervention_status
              ELSE 'SCHEDULED'::henvalt.intervention_status
            END,
            scheduled_at=p_scheduled_at,
            template_reference=p_template_reference,
            recipient_reference=p_recipient_reference,
            correlation_id=v_correlation,
            updated_at=now()
        WHERE id=v_intervention.id AND tenant_id=v_intervention.tenant_id
        RETURNING * INTO v_intervention;
        v_reactivated:=true;
      END IF;
    END IF;
    v_intervention_id:=v_intervention.id;
  ELSE
    INSERT INTO henvalt.recovery_interventions(
      tenant_id,sequence_id,opportunity_id,channel,status,step_number,
      scheduled_at,template_reference,recipient_reference,idempotency_key,correlation_id
    ) VALUES (
      v_recovery.tenant_id,v_recovery.id,v_recovery.opportunity_id,p_channel,
      CASE WHEN p_scheduled_at IS NULL OR p_scheduled_at<=now()
        THEN 'READY'::henvalt.intervention_status
        ELSE 'SCHEDULED'::henvalt.intervention_status END,
      p_step_number,p_scheduled_at,p_template_reference,p_recipient_reference,
      p_idempotency_key,v_correlation
    )
    RETURNING * INTO v_intervention;
    v_intervention_id:=v_intervention.id;
  END IF;

  v_job_payload:=jsonb_build_object(
    'tenant_id',v_intervention.tenant_id,
    'intervention_id',v_intervention.id,
    'correlation_id',COALESCE(v_intervention.correlation_id,v_correlation)
  );

  INSERT INTO henvalt.background_jobs(
    tenant_id,job_type,payload,priority,attempts,max_attempts,
    run_at,correlation_id,idempotency_key
  ) VALUES (
    v_intervention.tenant_id,v_job_type,v_job_payload,
    CASE v_opportunity.opportunity_type::text
      WHEN 'PAYMENT_FAILURE' THEN 5
      WHEN 'PAYMENT_DECLINED' THEN 5
      WHEN 'ABANDONED_CHECKOUT' THEN 10
      WHEN 'ABANDONED_CART' THEN 20
      WHEN 'BROWSE_ABANDONMENT' THEN 30
      ELSE 50
    END,
    0,20,
    COALESCE(v_intervention.scheduled_at,now()),
    COALESCE(v_intervention.correlation_id,v_correlation),
    'execute_intervention:'||v_intervention.id::text
  )
  ON CONFLICT(tenant_id,idempotency_key) DO UPDATE
  SET status='QUEUED',
      attempts=0,
      run_at=EXCLUDED.run_at,
      next_run_at=NULL,
      locked_at=NULL,
      locked_by=NULL,
      last_error=NULL,
      completed_at=NULL,
      updated_at=now()
  WHERE (
      henvalt.background_jobs.status='DEAD_LETTER'
      OR (v_reactivated AND henvalt.background_jobs.status='SUCCEEDED')
    )
    AND v_intervention.status IN ('READY','SCHEDULED')
    AND NOT EXISTS (
      SELECT 1 FROM henvalt.delivery_requests dr
      WHERE dr.tenant_id=v_intervention.tenant_id
        AND dr.intervention_id=v_intervention.id
    );

  IF NOT EXISTS (
    SELECT 1 FROM henvalt.background_jobs j
    WHERE j.tenant_id=v_intervention.tenant_id
      AND j.idempotency_key='execute_intervention:'||v_intervention.id::text
      AND j.job_type=v_job_type
      AND j.payload->>'intervention_id'=v_intervention.id::text
  ) THEN
    RAISE EXCEPTION 'Intervention queue idempotency conflict for %',v_intervention.id;
  END IF;

  RETURN v_intervention_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.enqueue_execute_intervention(p_intervention_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public', 'pg_temp'
AS $function$
DECLARE
  v_tenant_id uuid;
  v_status text;
  v_scheduled_at timestamptz;
  v_correlation_id uuid;
  v_job_id uuid;
  v_key text;
BEGIN
  SELECT ri.tenant_id, ri.status::text, ri.scheduled_at, ri.correlation_id
    INTO v_tenant_id, v_status, v_scheduled_at, v_correlation_id
    FROM henvalt.recovery_interventions ri
   WHERE ri.id = p_intervention_id
   FOR UPDATE;
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'Intervention not found'; END IF;
  v_key := 'execute_intervention:' || p_intervention_id::text;
  IF v_status NOT IN ('READY', 'SCHEDULED') THEN
    SELECT j.id INTO v_job_id FROM henvalt.background_jobs j
     WHERE j.tenant_id = v_tenant_id AND j.idempotency_key = v_key LIMIT 1;
    IF v_job_id IS NOT NULL THEN RETURN v_job_id; END IF;
    RAISE EXCEPTION 'Intervention is not schedulable (status=%)', v_status;
  END IF;
  INSERT INTO henvalt.background_jobs (
    tenant_id, job_type, payload, status, priority, attempts,
    max_attempts, run_at, correlation_id, idempotency_key
  ) VALUES (
    v_tenant_id, 'execute_intervention',
    jsonb_build_object('tenant_id', v_tenant_id, 'intervention_id', p_intervention_id, 'correlation_id', v_correlation_id),
    'QUEUED'::henvalt.job_status, 100, 0, 20,
    COALESCE(v_scheduled_at, now()), v_correlation_id, v_key
  )
  ON CONFLICT (tenant_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_job_id;
  IF v_job_id IS NULL THEN
    SELECT j.id INTO v_job_id FROM henvalt.background_jobs j
     WHERE j.tenant_id = v_tenant_id AND j.idempotency_key = v_key LIMIT 1;
  END IF;
  IF v_job_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM henvalt.background_jobs j
     WHERE j.id = v_job_id AND j.tenant_id = v_tenant_id
       AND j.job_type = 'execute_intervention'
       AND j.payload->>'intervention_id' = p_intervention_id::text
  ) THEN RAISE EXCEPTION 'Enqueue failed or idempotency conflict'; END IF;
  RETURN v_job_id;
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.create_intervention_and_enqueue(p_recovery_id uuid, p_channel henvalt.channel_type, p_step_number integer, p_scheduled_at timestamp with time zone, p_template_reference text, p_recipient_reference text, p_idempotency_key text, p_correlation_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public', 'pg_temp'
AS $function$
DECLARE
  v_intervention_id uuid;
  v_job_id uuid;
BEGIN
  v_intervention_id := henvalt.create_intervention(
    p_recovery_id,
    p_channel,
    p_step_number,
    p_scheduled_at,
    p_template_reference,
    p_recipient_reference,
    p_idempotency_key,
    p_correlation_id
  );

  v_job_id := henvalt.enqueue_execute_intervention(v_intervention_id);

  RETURN jsonb_build_object(
    'intervention_id', v_intervention_id,
    'job_id', v_job_id,
    'enqueued', true
  );
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.create_recovery_sequence(p_opportunity_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public'
AS $function$
  DECLARE
    v_opportunity henvalt.opportunities%ROWTYPE;
      v_recovery_id uuid;
      BEGIN

        SELECT *
          INTO v_opportunity
            FROM henvalt.opportunities
              WHERE id = p_opportunity_id
                FOR UPDATE;

                  IF NOT FOUND THEN
                      RAISE EXCEPTION
                            'Opportunity not found: %',
                                  p_opportunity_id;
                                    END IF;

                                      IF v_opportunity.status <> 'ELIGIBLE' THEN
                                          RAISE EXCEPTION
                                                'Opportunity is not eligible: %',
                                                      v_opportunity.status;
                                                        END IF;

                                                          SELECT id
                                                            INTO v_recovery_id
                                                              FROM henvalt.recovery_sequences
                                                                WHERE tenant_id = v_opportunity.tenant_id
                                                                    AND opportunity_id = p_opportunity_id;

                                                                      IF v_recovery_id IS NOT NULL THEN
                                                                          RETURN v_recovery_id;
                                                                            END IF;

                                                                              INSERT INTO henvalt.recovery_sequences (
                                                                                  tenant_id,
                                                                                      opportunity_id,
                                                                                          status,
                                                                                              started_at
                                                                                                )
                                                                                                  VALUES (
                                                                                                      v_opportunity.tenant_id,
                                                                                                          p_opportunity_id,
                                                                                                              'ACTIVE',
                                                                                                                  now()
                                                                                                                    )
                                                                                                                      RETURNING id INTO v_recovery_id;

                                                                                                                        UPDATE henvalt.opportunities
                                                                                                                          SET
                                                                                                                              status = 'ELIGIBLE',
                                                                                                                                  updated_at = now()
                                                                                                                                    WHERE id = p_opportunity_id;

                                                                                                                                      RETURN v_recovery_id;

                                                                                                                                      END;
                                                                                                                                      $function$;

CREATE OR REPLACE FUNCTION henvalt.evaluate_communication_eligibility(p_tenant_id uuid, p_customer_id uuid, p_country_code text, p_message_purpose text, p_evidence jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_customer henvalt.customers%ROWTYPE;
  v_policy henvalt.communication_jurisdiction_policies%ROWTYPE;
  v_country text := upper(nullif(btrim(p_country_code), ''));
  v_consent_state text;
  v_compliance jsonb;
  v_allowed boolean := false;
  v_basis text := 'none';
  v_reason text := 'insufficient_evidence';
  v_purpose text := lower(coalesce(p_message_purpose, ''));
  v_global_fallback boolean := false;
  v_consent_source text;
  v_consent_updated_at text;
  v_consent_timestamp timestamptz;
  v_explicit_consent boolean := false;
BEGIN
  IF p_tenant_id IS NULL OR p_customer_id IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','identity_required');
  END IF;

  SELECT * INTO v_customer
  FROM henvalt.customers
  WHERE id=p_customer_id AND tenant_id=p_tenant_id;

  IF NOT FOUND OR nullif(btrim(v_customer.email),'') IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','customer_or_email_missing');
  END IF;

  IF EXISTS (
    SELECT 1 FROM henvalt.email_suppressions s
    WHERE s.tenant_id=p_tenant_id AND s.active IS TRUE
      AND (s.customer_id=p_customer_id OR lower(s.email_normalized)=lower(v_customer.email))
  ) THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','active_suppression');
  END IF;

  IF lower(coalesce(v_customer.metadata->>'email_marketing_consent_state',''))='unsubscribed'
     OR lower(coalesce(v_customer.metadata->>'shopify_email_marketing_consent_state',''))='unsubscribed'
     OR lower(coalesce(v_customer.metadata->>'consent_state',''))='unsubscribed' THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','explicit_unsubscribe_or_nonconsent');
  END IF;

  IF v_country IS NULL OR NOT EXISTS (
    SELECT 1 FROM henvalt.country_code_registry r
    WHERE r.country_code=v_country AND r.enabled IS TRUE
  ) THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','recipient_jurisdiction_unknown','country_code',v_country);
  END IF;

  v_consent_state := lower(coalesce(
    v_customer.metadata->>'email_marketing_consent_state',
    v_customer.metadata->>'shopify_email_marketing_consent_state',
    v_customer.metadata->>'consent_state',
    ''
  ));
  v_consent_source := COALESCE(nullif(btrim(v_customer.metadata->>'email_consent_source'),''),CASE WHEN v_customer.metadata->>'source'='shopify_email_marketing_consent_webhook' THEN 'shopify_customer_marketing_consent' ELSE NULL END);
  v_consent_updated_at := COALESCE(nullif(btrim(v_customer.metadata->>'consent_updated_at'),''), nullif(btrim(v_customer.metadata->>'email_marketing_consent_updated_at'),''));

  IF v_consent_updated_at IS NOT NULL THEN
    BEGIN
      v_consent_timestamp := v_consent_updated_at::timestamptz;
    EXCEPTION WHEN others THEN
      v_consent_timestamp := NULL;
    END;
  END IF;

  v_explicit_consent :=
    v_customer.email_consent IS TRUE
    AND v_consent_state='subscribed'
    AND v_consent_source='shopify_customer_marketing_consent'
    AND v_consent_timestamp IS NOT NULL
    AND v_consent_timestamp <= now() + interval '5 minutes';

  SELECT * INTO v_policy
  FROM henvalt.communication_jurisdiction_policies
  WHERE country_code=v_country AND enabled IS TRUE;

  IF NOT FOUND THEN
    v_global_fallback := true;
    v_policy.policy_profile := 'GLOBAL_EXPLICIT_CONSENT';
    v_policy.policy_version := '2026-11-global-baseline-v2';
  END IF;

  SELECT COALESCE(settings->'messaging_compliance','{}'::jsonb)
  INTO v_compliance
  FROM henvalt.tenants
  WHERE id=p_tenant_id;

  -- Sender identity is assembled from the Shopify shop identity and HENVALT's
  -- managed sending identity. Do not require a separate merchant profile globally.
  -- Jurisdiction-specific mandatory fields remain enforced below.

  IF v_country='US' AND NOT COALESCE((v_compliance->>'postal_address_present')::boolean,false) THEN
    RETURN jsonb_build_object(
      'allowed',false,'decision','DENY','reason','us_postal_address_missing',
      'country_code',v_country,'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version
    );
  END IF;

  IF v_explicit_consent AND v_global_fallback THEN
    RETURN jsonb_build_object(
      'allowed',true,'decision','ALLOW',
      'basis','verified_shopify_subscribed_consent',
      'reason','authoritative_shopify_consent_state_and_timestamp_present',
      'country_code',v_country,
      'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version,
      'consent_source',v_consent_source,
      'consent_updated_at',v_consent_timestamp,
      'evaluated_at',now()
    );
  END IF;

  IF v_global_fallback THEN
    RETURN jsonb_build_object(
      'allowed',false,'decision','DENY',
      'reason','global_explicit_consent_evidence_incomplete',
      'country_code',v_country,
      'policy_profile',v_policy.policy_profile,
      'policy_version',v_policy.policy_version,
      'required_evidence',jsonb_build_array(
        'email_consent_true',
        'authoritative_shopify_subscribed_state',
        'recognized_shopify_consent_source',
        'valid_non_future_consent_timestamp'
      )
    );
  END IF;

  IF v_policy.policy_profile='US_CAN_SPAM' THEN
    IF coalesce((v_compliance->>'can_spam_compliance_confirmed')::boolean,false)
      AND coalesce((p_evidence->>'merchant_identity_present')::boolean,false)
      AND coalesce((p_evidence->>'postal_address_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false)
      AND v_purpose IN ('abandoned_checkout_recovery','abandoned_cart_recovery') THEN
      v_allowed:=true; v_basis:='us_can_spam_commercial_email_compliance';
      v_reason:='merchant_attested_can_spam_controls_and_recovery_purpose';
    ELSE
      v_reason:='us_merchant_compliance_or_message_requirements_missing';
    END IF;
  ELSIF v_policy.policy_profile='UK_PECR' THEN
    IF coalesce((p_evidence->>'contact_collected_directly')::boolean,false)
      AND coalesce((p_evidence->>'obtained_while_negotiating_sale')::boolean,false)
      AND coalesce((p_evidence->>'similar_products_only')::boolean,false)
      AND coalesce((p_evidence->>'opt_out_offered_at_collection')::boolean,false)
      AND coalesce((p_evidence->>'opt_out_in_message')::boolean,false)
      AND coalesce((p_evidence->>'soft_opt_in_not_declined')::boolean,false) THEN
      v_allowed:=true; v_basis:='uk_pecr_products_services_soft_opt_in';
      v_reason:='all_soft_opt_in_evidence_present';
    ELSE
      v_reason:='uk_soft_opt_in_evidence_incomplete';
    END IF;
  ELSIF v_policy.policy_profile='CA_CASL' THEN
    IF coalesce((p_evidence->>'casl_implied_consent_verified')::boolean,false)
      AND coalesce((p_evidence->>'casl_consent_expiry_valid')::boolean,false)
      AND coalesce((p_evidence->>'casl_identification_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false) THEN
      v_allowed:=true; v_basis:='canada_casl_documented_implied_consent';
      v_reason:='merchant_supplied_casl_evidence_present';
    ELSE
      v_reason:='abandoned_cart_alone_is_not_casl_consent';
    END IF;
  ELSIF v_policy.policy_profile='AU_SPAM_ACT' THEN
    IF coalesce((p_evidence->>'au_inferred_consent_verified')::boolean,false)
      AND coalesce((p_evidence->>'au_relevance_to_relationship_verified')::boolean,false)
      AND coalesce((p_evidence->>'sender_identification_present')::boolean,false)
      AND coalesce((p_evidence->>'unsubscribe_mechanism_present')::boolean,false) THEN
      v_allowed:=true; v_basis:='australia_documented_inferred_consent';
      v_reason:='merchant_supplied_inferred_consent_evidence_present';
    ELSE
      v_reason:='australian_consent_evidence_incomplete';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'allowed',v_allowed,
    'decision',CASE WHEN v_allowed THEN 'ALLOW' ELSE 'DENY' END,
    'reason',v_reason,
    'basis',CASE WHEN v_allowed THEN v_basis ELSE NULL END,
    'country_code',v_country,
    'policy_profile',v_policy.policy_profile,
    'policy_version',v_policy.policy_version,
    'message_purpose',v_purpose,
    'evaluated_at',now()
  );
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.evaluate_opportunity_communication_eligibility(p_tenant_id uuid, p_opportunity_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_customer_id uuid;
  v_country text;
  v_country_source text;
  v_purpose text;
  v_evidence jsonb;
  v_result jsonb;
BEGIN
  SELECT
    op.customer_id,
    COALESCE(NULLIF(upper(btrim(ck.metadata->>'country_code')), ''),
             NULLIF(upper(btrim(c.metadata->>'country_code')), '')),
    COALESCE(ck.metadata->>'country_code_source', c.metadata->>'country_code_source'),
    CASE op.opportunity_type::text
      WHEN 'ABANDONED_CHECKOUT' THEN 'abandoned_checkout_recovery'
      WHEN 'ABANDONED_CART' THEN 'abandoned_cart_recovery'
      WHEN 'BROWSE_ABANDONMENT' THEN 'browse_abandonment_recovery'
      ELSE lower(op.opportunity_type::text) || '_recovery'
    END,
    COALESCE(t.settings->'messaging_compliance','{}'::jsonb)
  INTO v_customer_id, v_country, v_country_source, v_purpose, v_evidence
  FROM henvalt.opportunities op
  JOIN henvalt.tenants t ON t.id=op.tenant_id
  LEFT JOIN henvalt.customers c ON c.id=op.customer_id AND c.tenant_id=op.tenant_id
  LEFT JOIN henvalt.checkouts ck ON ck.id=op.checkout_id AND ck.tenant_id=op.tenant_id
  WHERE op.id=p_opportunity_id AND op.tenant_id=p_tenant_id;

  IF NOT FOUND OR v_customer_id IS NULL THEN
    RETURN jsonb_build_object('allowed',false,'decision','DENY','reason','opportunity_or_customer_missing');
  END IF;

  v_result := henvalt.evaluate_communication_eligibility(
    p_tenant_id, v_customer_id, v_country, v_purpose, v_evidence
  );

  RETURN v_result || jsonb_build_object(
    'country_code_source', v_country_source,
    'opportunity_id', p_opportunity_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.evaluate_eligibility(p_opportunity_id uuid)
 RETURNS henvalt.opportunity_status
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'henvalt', 'public'
AS $function$
DECLARE
  v_opportunity henvalt.opportunities%ROWTYPE;
  v_customer henvalt.customers%ROWTYPE;
  v_existing_active integer;
BEGIN
  SELECT * INTO v_opportunity
  FROM henvalt.opportunities
  WHERE id = p_opportunity_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Opportunity not found: %', p_opportunity_id;
  END IF;

  IF v_opportunity.value_at_risk <= 0 THEN
    RETURN 'INELIGIBLE';
  END IF;

  IF v_opportunity.expires_at IS NOT NULL AND v_opportunity.expires_at <= now() THEN
    RETURN 'EXPIRED';
  END IF;

  IF v_opportunity.status IN ('RECOVERED', 'CLOSED', 'EXPIRED', 'SUPPRESSED') THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF v_opportunity.checkout_id IS NOT NULL AND EXISTS (
    SELECT 1
    FROM henvalt.orders o
    WHERE o.tenant_id = v_opportunity.tenant_id
      AND o.checkout_id = v_opportunity.checkout_id
      AND (
        v_opportunity.opportunity_type::text IN (
          'ABANDONED_CHECKOUT', 'ABANDONED_CART', 'BROWSE_ABANDONMENT'
        )
        OR o.cancelled_at IS NOT NULL
        OR lower(COALESCE(o.financial_status, '')) IN (
          'paid', 'refunded', 'partially_refunded', 'voided'
        )
      )
  ) THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM henvalt.recovery_sequences rs
    WHERE rs.tenant_id = v_opportunity.tenant_id
      AND rs.opportunity_id = v_opportunity.id
      AND rs.status IN ('RECOVERED', 'CANCELLED', 'EXPIRED', 'NOT_RECOVERED')
  ) THEN
    RETURN 'SUPPRESSED';
  END IF;

  IF v_opportunity.customer_id IS NULL THEN
    RETURN 'INELIGIBLE';
  END IF;

  SELECT * INTO v_customer
  FROM henvalt.customers
  WHERE id = v_opportunity.customer_id
    AND tenant_id = v_opportunity.tenant_id;

  IF NOT FOUND THEN
    RETURN 'INELIGIBLE';
  END IF;

  IF NOT COALESCE(
    (henvalt.evaluate_opportunity_communication_eligibility(
      v_opportunity.tenant_id, v_opportunity.id
    )->>'allowed')::boolean,
    false
  ) THEN
    RETURN 'INELIGIBLE';
  END IF;

  SELECT count(*) INTO v_existing_active
  FROM henvalt.recovery_sequences rs
  JOIN henvalt.opportunities o ON o.id = rs.opportunity_id
  WHERE rs.tenant_id = v_opportunity.tenant_id
    AND o.customer_id = v_opportunity.customer_id
    AND o.id <> v_opportunity.id
    AND rs.status IN ('SCHEDULED', 'ACTIVE', 'PAUSED');

  IF v_existing_active > 0 THEN
    RETURN 'SUPPRESSED';
  END IF;

  RETURN 'ELIGIBLE';
END;
$function$;

CREATE OR REPLACE FUNCTION henvalt.reconcile_deferred_payment_webhooks(p_limit integer DEFAULT 10)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'henvalt', 'pg_temp'
AS $function$
DECLARE
  v_event record;
  v_order record;
  v_canonical record;
  v_opportunity_id uuid;
  v_sequence_id uuid;
  v_delay integer;
  v_attempts integer;
  v_processed integer := 0;
  v_retried integer := 0;
  v_skipped integer := 0;
  v_dead_lettered integer := 0;
  v_error text;
BEGIN
  FOR v_event IN
    SELECT w.id, w.tenant_id, w.payload, w.metadata
      FROM henvalt.webhook_events w
     WHERE w.topic = 'order_transactions/create'
       AND w.processing_status = 'FAILED'
       AND COALESCE((w.metadata->>'payment_reconciliation_pending')::boolean, false) IS TRUE
       AND COALESCE(NULLIF(w.metadata->>'payment_reconciliation_next_at','')::timestamptz, now()) <= now()
     ORDER BY w.received_at ASC
     FOR UPDATE SKIP LOCKED
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit,10),100))
  LOOP
    v_attempts := COALESCE(NULLIF(v_event.metadata->>'payment_reconciliation_attempts','')::integer, 0) + 1;
    v_error := NULL;

    BEGIN
      SELECT o.id AS order_id, o.customer_id,
             COALESCE(
               o.checkout_id,
               (
                 SELECT ck.id
                   FROM henvalt.checkouts ck
                  WHERE ck.tenant_id = o.tenant_id
                    AND ck.checkout_token = NULLIF(o.metadata->>'checkout_token','')
                    AND (ck.customer_id IS NULL OR ck.customer_id = o.customer_id)
                  ORDER BY ck.updated_at DESC
                  LIMIT 1
               )
             ) AS checkout_id,
             o.cancelled_at, o.financial_status,
             c.email, c.email_consent, t.status AS tenant_status
        INTO v_order
        FROM henvalt.orders o
        LEFT JOIN henvalt.customers c
          ON c.id = o.customer_id AND c.tenant_id = o.tenant_id
        JOIN henvalt.tenants t ON t.id = o.tenant_id
       WHERE o.tenant_id = v_event.tenant_id
         AND o.shopify_order_id = v_event.payload->>'order_id'
       LIMIT 1;

      IF NOT FOUND OR v_order.customer_id IS NULL OR v_order.checkout_id IS NULL
         OR v_order.email IS NULL THEN
        RAISE EXCEPTION 'ORDER_CUSTOMER_OR_CHECKOUT_PROJECTION_PENDING';
      END IF;

      IF v_order.checkout_id IS NOT NULL THEN
        UPDATE henvalt.orders
           SET checkout_id = v_order.checkout_id,
               updated_at = now()
         WHERE id = v_order.order_id
           AND tenant_id = v_event.tenant_id
           AND checkout_id IS NULL;
      END IF;

      IF v_order.cancelled_at IS NOT NULL
         OR lower(COALESCE(v_order.financial_status,'')) IN ('paid','refunded','partially_refunded','voided')
         OR v_order.email_consent IS DISTINCT FROM true
         OR v_order.tenant_status::text <> 'ACTIVE' THEN
        UPDATE henvalt.webhook_events
           SET processing_status = 'PROCESSED',
               processed_at = now(),
               metadata = COALESCE(metadata,'{}'::jsonb)
                 || jsonb_build_object(
                   'payment_reconciliation_pending', false,
                   'payment_reconciliation_completed_at', now(),
                   'payment_reconciliation_result', CASE
                     WHEN v_order.cancelled_at IS NOT NULL THEN 'order_cancelled'
                     WHEN lower(COALESCE(v_order.financial_status,'')) IN ('paid','refunded','partially_refunded','voided') THEN 'order_no_longer_payable'
                     WHEN v_order.email_consent IS DISTINCT FROM true THEN 'email_consent_not_valid'
                     ELSE 'tenant_inactive'
                   END
                 )
         WHERE id = v_event.id;
        v_skipped := v_skipped + 1;
        CONTINUE;
      END IF;

      SELECT ce.id, ce.correlation_id
        INTO v_canonical
        FROM henvalt.canonical_events ce
       WHERE ce.tenant_id = v_event.tenant_id
         AND ce.webhook_event_id = v_event.id
       ORDER BY ce.created_at DESC
       LIMIT 1;

      IF v_canonical.id IS NULL THEN
        RAISE EXCEPTION 'CANONICAL_PAYMENT_EVENT_NOT_FOUND';
      END IF;

      SELECT o.opportunity_id
        INTO v_opportunity_id
        FROM henvalt.create_opportunity_idempotent(
          v_event.tenant_id,
          v_canonical.id,
          v_order.customer_id,
          v_order.checkout_id,
          'PAYMENT_FAILURE'::henvalt.opportunity_type,
          NULLIF(v_event.payload->>'amount','')::numeric,
          LEFT(COALESCE(v_event.payload->>'currency','USD'),3)::character(3),
          0.85,
          'shopify:' || v_event.tenant_id::text || ':payment:' || (v_event.payload->>'id') || ':opportunity',
          NULL,
          v_canonical.correlation_id
        ) o;

      PERFORM henvalt.apply_eligibility(
        v_opportunity_id,
        henvalt.evaluate_eligibility(v_opportunity_id)
      );

      IF EXISTS (
        SELECT 1 FROM henvalt.opportunities o
         WHERE o.id = v_opportunity_id
           AND o.tenant_id = v_event.tenant_id
           AND o.status = 'ELIGIBLE'
      ) THEN
        v_sequence_id := henvalt.create_recovery_sequence(v_opportunity_id);
        v_delay := henvalt.get_recovery_flow_delay(v_event.tenant_id, 'PAYMENT_FAILURE');
        IF v_delay IS NULL OR v_delay < 5 OR v_delay > 10080 THEN
          RAISE EXCEPTION 'PAYMENT_RECOVERY_DELAY_INVALID';
        END IF;

        PERFORM henvalt.create_intervention_and_enqueue(
          v_sequence_id,
          'EMAIL'::henvalt.channel_type,
          1,
          now() + make_interval(mins => v_delay),
          'payment_failure',
          v_order.email,
          'shopify:' || v_event.tenant_id::text || ':payment:' || (v_event.payload->>'id') || ':intervention:EMAIL:1',
          v_canonical.correlation_id
        );
      END IF;

      UPDATE henvalt.webhook_events
         SET processing_status = 'PROCESSED',
             processed_at = now(),
             metadata = COALESCE(metadata,'{}'::jsonb)
               || jsonb_build_object(
                 'payment_reconciliation_pending', false,
                 'payment_reconciliation_completed_at', now(),
                 'payment_reconciliation_result', CASE
                   WHEN EXISTS (
                     SELECT 1 FROM henvalt.opportunities o
                      WHERE o.id = v_opportunity_id AND o.status = 'ELIGIBLE'
                   ) THEN 'recovered_to_opportunity_and_sequence'
                   ELSE 'processed_without_eligible_recovery'
                 END,
                 'payment_reconciliation_opportunity_id', v_opportunity_id
               )
       WHERE id = v_event.id;

      v_processed := v_processed + 1;

    EXCEPTION WHEN OTHERS THEN
      v_error := SQLSTATE || ':' || SQLERRM;
      IF v_attempts >= 60 THEN
        UPDATE henvalt.webhook_events
           SET processing_status = 'FAILED',
               processed_at = now(),
               metadata = COALESCE(metadata,'{}'::jsonb)
                 || jsonb_build_object(
                   'payment_reconciliation_pending', false,
                   'payment_reconciliation_dead_lettered_at', now(),
                   'payment_reconciliation_attempts', v_attempts,
                   'payment_reconciliation_error', left(v_error,500)
                 )
         WHERE id = v_event.id;
        v_dead_lettered := v_dead_lettered + 1;
      ELSE
        UPDATE henvalt.webhook_events
           SET processing_status = 'FAILED',
               processed_at = now(),
               metadata = COALESCE(metadata,'{}'::jsonb)
                 || jsonb_build_object(
                   'payment_reconciliation_pending', true,
                   'payment_reconciliation_attempts', v_attempts,
                   'payment_reconciliation_next_at', now() + make_interval(secs =>
                     CASE
                       WHEN v_attempts <= 2 THEN 60
                       WHEN v_attempts <= 5 THEN 300
                       WHEN v_attempts <= 10 THEN 900
                       ELSE 1800
                     END
                   ),
                   'payment_reconciliation_error', left(v_error,500)
                 )
         WHERE id = v_event.id;
        v_retried := v_retried + 1;
      END IF;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'processed',v_processed,
    'retried',v_retried,
    'skipped',v_skipped,
    'dead_lettered',v_dead_lettered
  );
END;
$function$;

REVOKE ALL ON FUNCTION henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb),
  henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb),
  henvalt.create_opportunity_idempotent(uuid,uuid,uuid,uuid,henvalt.opportunity_type,numeric,character,numeric,text,timestamp with time zone,uuid),
  henvalt.get_recovery_flow_delay(uuid,text),
  henvalt.defer_payment_webhook_reconciliation(uuid,text),
  henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid),
  henvalt.enqueue_execute_intervention(uuid),
  henvalt.create_intervention_and_enqueue(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid),
  henvalt.create_recovery_sequence(uuid),
  henvalt.evaluate_communication_eligibility(uuid,uuid,text,text,jsonb),
  henvalt.evaluate_opportunity_communication_eligibility(uuid,uuid),
  henvalt.evaluate_eligibility(uuid),
  henvalt.reconcile_deferred_payment_webhooks(integer) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION henvalt.upsert_customer(uuid,text,text,text,text,text,boolean,boolean,boolean,jsonb),
  henvalt.upsert_checkout(uuid,text,uuid,text,text,text,numeric,character,text,jsonb),
  henvalt.create_opportunity_idempotent(uuid,uuid,uuid,uuid,henvalt.opportunity_type,numeric,character,numeric,text,timestamp with time zone,uuid),
  henvalt.get_recovery_flow_delay(uuid,text),
  henvalt.defer_payment_webhook_reconciliation(uuid,text),
  henvalt.create_intervention(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid),
  henvalt.enqueue_execute_intervention(uuid),
  henvalt.create_intervention_and_enqueue(uuid,henvalt.channel_type,integer,timestamp with time zone,text,text,text,uuid),
  henvalt.create_recovery_sequence(uuid),
  henvalt.evaluate_communication_eligibility(uuid,uuid,text,text,jsonb),
  henvalt.evaluate_opportunity_communication_eligibility(uuid,uuid),
  henvalt.evaluate_eligibility(uuid),
  henvalt.reconcile_deferred_payment_webhooks(integer) TO service_role;

COMMIT;

