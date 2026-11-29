-- Migration 0006: Row-Level Security, Restricted AI Role & Analytics Views
-- Enforces deny-all default for anon/authenticated on every table in core, pii, ai.
-- Creates agent_analyst (NOLOGIN) with read-only access to analytics & ai.knowledge_embeddings,
-- insert-only access to ai.agent_actions (proposed status only), and ZERO access to pii or core.

-- =============================================================================
-- 1. Enable Row-Level Security on EVERY table in core, pii, and ai (Rule 9)
--    With zero permissive policies for anon/authenticated, posture is deny-all.
-- =============================================================================

-- core schema tables (23)
ALTER TABLE core.brands                      ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.sales_channels              ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.ad_accounts                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.products                    ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.product_variants            ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.bom_components              ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.channel_listings            ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.locations                   ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.inventory_ledger            ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.inventory_levels            ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.inventory_sync_outbox       ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.vendors                     ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.vendor_skus                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.purchase_orders             ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.purchase_order_items        ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.po_receipts                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.customers                   ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.customer_channel_identities ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.orders                      ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.order_items                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.order_item_components       ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.fulfillments                ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.ad_spend_daily              ENABLE ROW LEVEL SECURITY;

-- pii schema tables (1)
ALTER TABLE pii.customer_profiles            ENABLE ROW LEVEL SECURITY;

-- ai schema tables (2)
ALTER TABLE ai.knowledge_embeddings          ENABLE ROW LEVEL SECURITY;
ALTER TABLE ai.agent_actions                 ENABLE ROW LEVEL SECURITY;

-- =============================================================================
-- 2. Lock down schema & object privileges for PUBLIC, anon, authenticated,
--    and ensure service_role retains backend operational access.
-- =============================================================================
REVOKE ALL ON SCHEMA core, pii, analytics, ai FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA core, pii, analytics, ai FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA core, pii, analytics, ai FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA core, pii, analytics, ai FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON SCHEMA core, pii, analytics, ai FROM anon;
        REVOKE ALL ON ALL TABLES IN SCHEMA core, pii, analytics, ai FROM anon;
        REVOKE ALL ON ALL SEQUENCES IN SCHEMA core, pii, analytics, ai FROM anon;
        REVOKE ALL ON ALL FUNCTIONS IN SCHEMA core, pii, analytics, ai FROM anon;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE ALL ON SCHEMA core, pii, analytics, ai FROM authenticated;
        REVOKE ALL ON ALL TABLES IN SCHEMA core, pii, analytics, ai FROM authenticated;
        REVOKE ALL ON ALL SEQUENCES IN SCHEMA core, pii, analytics, ai FROM authenticated;
        REVOKE ALL ON ALL FUNCTIONS IN SCHEMA core, pii, analytics, ai FROM authenticated;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        GRANT USAGE ON SCHEMA core, pii, analytics, ai, extensions TO service_role;
        GRANT ALL ON ALL TABLES IN SCHEMA core, pii, analytics, ai TO service_role;
        GRANT ALL ON ALL SEQUENCES IN SCHEMA core, pii, analytics, ai TO service_role;
        GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA core, pii, analytics, ai TO service_role;
    END IF;
END
$$;

-- =============================================================================
-- 3. Idempotently create restricted agent_analyst role (NOLOGIN)
-- =============================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agent_analyst') THEN
        CREATE ROLE agent_analyst NOLOGIN NOINHERIT;
    END IF;
END
$$;

-- Enforce zero privileges on core and pii
REVOKE ALL ON SCHEMA core, pii, analytics, ai FROM agent_analyst;
REVOKE ALL ON ALL TABLES IN SCHEMA core, pii, analytics, ai FROM agent_analyst;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA core, pii, analytics, ai FROM agent_analyst;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA core, pii, analytics, ai FROM agent_analyst;

-- Grant strictly scoped usage to analytics, ai, and extensions (for pgvector operators)
GRANT USAGE ON SCHEMA analytics TO agent_analyst;
GRANT USAGE ON SCHEMA ai TO agent_analyst;
GRANT USAGE ON SCHEMA extensions TO agent_analyst;

-- Read-only on ai.knowledge_embeddings; insert-only on ai.agent_actions
GRANT SELECT ON ai.knowledge_embeddings TO agent_analyst;
GRANT INSERT ON ai.agent_actions TO agent_analyst;

-- RLS policies for agent_analyst on ai tables
DROP POLICY IF EXISTS agent_analyst_read_embeddings ON ai.knowledge_embeddings;
CREATE POLICY agent_analyst_read_embeddings
    ON ai.knowledge_embeddings
    FOR SELECT
    TO agent_analyst
    USING (TRUE);

DROP POLICY IF EXISTS agent_analyst_propose_actions ON ai.agent_actions;
CREATE POLICY agent_analyst_propose_actions
    ON ai.agent_actions
    FOR INSERT
    TO agent_analyst
    WITH CHECK (status = 'proposed');

-- =============================================================================
-- 4. Analytics View: analytics.v_daily_unit_economics (Zero PII)
--    Runs with view-owner privileges (default security_invoker = false) so
--    agent_analyst can read aggregated metrics without direct grants on core.
-- =============================================================================
CREATE OR REPLACE VIEW analytics.v_daily_unit_economics AS
WITH order_item_cogs AS (
    -- Pre-aggregate per order to avoid join fan-out; uses component-level COGS
    -- when 3-model-number / bundle component rows exist, else line-level COGS.
    SELECT
        oi.order_id,
        SUM(oi.quantity)::INTEGER AS units_sold,
        SUM(
            CASE
                WHEN comp.order_item_id IS NOT NULL THEN comp.component_cogs_cents
                ELSE (oi.quantity::BIGINT * oi.unit_cogs_cents)
            END
        )::BIGINT AS cogs_cents
    FROM core.order_items oi
    LEFT JOIN (
        SELECT
            order_item_id,
            SUM(quantity_consumed::BIGINT * unit_cogs_cents)::BIGINT AS component_cogs_cents
        FROM core.order_item_components
        GROUP BY order_item_id
    ) comp
      ON comp.order_item_id = oi.id
    GROUP BY oi.order_id
),
order_shipping_costs AS (
    SELECT
        f.order_id,
        SUM(f.shipping_cost_cents)::BIGINT AS actual_shipping_cost_cents
    FROM core.fulfillments f
    WHERE f.status <> 'cancelled'
    GROUP BY f.order_id
),
daily_orders AS (
    SELECT
        o.brand_id,
        (o.ordered_at AT TIME ZONE b.timezone)::DATE AS metric_date,
        COUNT(o.id)::INTEGER AS orders_count,
        COUNT(o.id) FILTER (WHERE o.is_first_order)::INTEGER AS new_customer_orders_count,
        COUNT(o.id) FILTER (WHERE NOT o.is_first_order)::INTEGER AS returning_customer_orders_count,
        COALESCE(SUM(oic.units_sold), 0)::INTEGER AS units_sold,
        COALESCE(SUM(o.subtotal_cents), 0)::BIGINT AS gross_sales_cents,
        COALESCE(SUM(o.discount_cents), 0)::BIGINT AS discount_cents,
        COALESCE(SUM(o.shipping_charged_cents), 0)::BIGINT AS shipping_charged_cents,
        COALESCE(SUM(o.tax_cents), 0)::BIGINT AS tax_cents,
        COALESCE(SUM(o.total_cents), 0)::BIGINT AS gross_revenue_cents,
        COALESCE(SUM(o.refunded_cents), 0)::BIGINT AS refunded_cents,
        COALESCE(
            SUM(o.subtotal_cents - o.discount_cents + o.shipping_charged_cents - o.refunded_cents),
            0
        )::BIGINT AS net_revenue_cents,
        COALESCE(SUM(oic.cogs_cents), 0)::BIGINT AS cogs_cents,
        COALESCE(SUM(osc.actual_shipping_cost_cents), 0)::BIGINT AS actual_shipping_cost_cents,
        COALESCE(SUM(o.processing_fee_cents), 0)::BIGINT AS processing_fee_cents,
        COALESCE(SUM(o.platform_fee_cents), 0)::BIGINT AS platform_fee_cents
    FROM core.orders o
    JOIN core.brands b
      ON b.id = o.brand_id
    LEFT JOIN order_item_cogs oic
      ON oic.order_id = o.id
    LEFT JOIN order_shipping_costs osc
      ON osc.order_id = o.id
    WHERE o.order_status <> 'cancelled'
      AND o.financial_status <> 'voided'
    GROUP BY o.brand_id, (o.ordered_at AT TIME ZONE b.timezone)::DATE
),
daily_ads AS (
    SELECT
        a.brand_id,
        a.spend_date AS metric_date,
        COALESCE(SUM(a.spend_cents), 0)::BIGINT AS ad_spend_cents,
        COALESCE(SUM(a.impressions), 0)::BIGINT AS ad_impressions,
        COALESCE(SUM(a.clicks), 0)::BIGINT AS ad_clicks,
        COALESCE(SUM(a.platform_revenue_cents), 0)::BIGINT AS platform_reported_revenue_cents
    FROM core.ad_spend_daily a
    GROUP BY a.brand_id, a.spend_date
),
combined AS (
    SELECT
        COALESCE(dord.brand_id, dads.brand_id) AS brand_id,
        COALESCE(dord.metric_date, dads.metric_date) AS metric_date,
        COALESCE(dord.orders_count, 0) AS orders_count,
        COALESCE(dord.new_customer_orders_count, 0) AS new_customer_orders_count,
        COALESCE(dord.returning_customer_orders_count, 0) AS returning_customer_orders_count,
        COALESCE(dord.units_sold, 0) AS units_sold,
        COALESCE(dord.gross_sales_cents, 0::BIGINT) AS gross_sales_cents,
        COALESCE(dord.discount_cents, 0::BIGINT) AS discount_cents,
        COALESCE(dord.shipping_charged_cents, 0::BIGINT) AS shipping_charged_cents,
        COALESCE(dord.tax_cents, 0::BIGINT) AS tax_cents,
        COALESCE(dord.gross_revenue_cents, 0::BIGINT) AS gross_revenue_cents,
        COALESCE(dord.refunded_cents, 0::BIGINT) AS refunded_cents,
        COALESCE(dord.net_revenue_cents, 0::BIGINT) AS net_revenue_cents,
        COALESCE(dord.cogs_cents, 0::BIGINT) AS cogs_cents,
        COALESCE(dord.actual_shipping_cost_cents, 0::BIGINT) AS actual_shipping_cost_cents,
        COALESCE(dord.processing_fee_cents, 0::BIGINT) AS processing_fee_cents,
        COALESCE(dord.platform_fee_cents, 0::BIGINT) AS platform_fee_cents,
        COALESCE(dads.ad_spend_cents, 0::BIGINT) AS ad_spend_cents,
        COALESCE(dads.ad_impressions, 0::BIGINT) AS ad_impressions,
        COALESCE(dads.ad_clicks, 0::BIGINT) AS ad_clicks,
        COALESCE(dads.platform_reported_revenue_cents, 0::BIGINT) AS platform_reported_revenue_cents
    FROM daily_orders dord
    FULL OUTER JOIN daily_ads dads
      ON dads.brand_id = dord.brand_id
     AND dads.metric_date = dord.metric_date
),
economics AS (
    SELECT
        c.*,
        (c.net_revenue_cents - c.cogs_cents)::BIGINT AS gross_profit_cents,
        (
            c.net_revenue_cents
            - c.cogs_cents
            - c.actual_shipping_cost_cents
            - c.processing_fee_cents
            - c.platform_fee_cents
        )::BIGINT AS contribution_margin_before_ads_cents,
        (
            c.net_revenue_cents
            - c.cogs_cents
            - c.actual_shipping_cost_cents
            - c.processing_fee_cents
            - c.platform_fee_cents
            - c.ad_spend_cents
        )::BIGINT AS contribution_margin_cents
    FROM combined c
)
SELECT
    e.brand_id,
    b.slug AS brand_slug,
    b.name AS brand_name,
    b.default_currency AS currency,
    e.metric_date,
    e.orders_count,
    e.new_customer_orders_count,
    e.returning_customer_orders_count,
    e.units_sold,
    e.gross_sales_cents,
    e.discount_cents,
    e.shipping_charged_cents,
    e.tax_cents,
    e.gross_revenue_cents,
    e.refunded_cents,
    e.net_revenue_cents,
    e.cogs_cents,
    e.actual_shipping_cost_cents,
    e.processing_fee_cents,
    e.platform_fee_cents,
    e.ad_spend_cents,
    e.ad_impressions,
    e.ad_clicks,
    e.platform_reported_revenue_cents,
    e.gross_profit_cents,
    e.contribution_margin_before_ads_cents,
    e.contribution_margin_cents,
    CASE
        WHEN e.orders_count > 0
            THEN ROUND(e.net_revenue_cents::NUMERIC / e.orders_count::NUMERIC)::BIGINT
        ELSE 0::BIGINT
    END AS aov_cents,
    CASE
        WHEN e.orders_count > 0
            THEN ROUND(e.ad_spend_cents::NUMERIC / e.orders_count::NUMERIC)::BIGINT
        ELSE NULL::BIGINT
    END AS blended_cac_cents,
    CASE
        WHEN e.new_customer_orders_count > 0
            THEN ROUND(e.ad_spend_cents::NUMERIC / e.new_customer_orders_count::NUMERIC)::BIGINT
        ELSE NULL::BIGINT
    END AS new_customer_cac_cents,
    CASE
        WHEN e.ad_spend_cents > 0
            THEN ROUND(e.net_revenue_cents::NUMERIC / e.ad_spend_cents::NUMERIC, 4)
        ELSE NULL::NUMERIC
    END AS mer,
    CASE
        WHEN e.net_revenue_cents > 0
            THEN ROUND((e.contribution_margin_cents::NUMERIC / e.net_revenue_cents::NUMERIC) * 100, 2)
        ELSE NULL::NUMERIC
    END AS contribution_margin_pct
FROM economics e
JOIN core.brands b
  ON b.id = e.brand_id;

COMMENT ON VIEW analytics.v_daily_unit_economics IS
    'Daily per-brand unit economics (net revenue, COGS, fees, ad spend, MER, blended/new-customer CAC, contribution margin). Zero PII.';

-- =============================================================================
-- 5. Analytics View: analytics.v_inventory_reorder_alerts (Zero PII)
--    Flags SKUs where days-of-supply < vendor lead time and calculates
--    case-pack/MOQ-compliant suggested reorder quantities.
-- =============================================================================
CREATE OR REPLACE VIEW analytics.v_inventory_reorder_alerts AS
WITH stock_by_variant AS (
    SELECT
        il.brand_id,
        il.variant_id,
        COALESCE(SUM(il.on_hand), 0)::INTEGER AS total_on_hand,
        COALESCE(SUM(il.reserved), 0)::INTEGER AS total_reserved,
        COALESCE(SUM(il.incoming), 0)::INTEGER AS total_incoming,
        COALESCE(SUM(il.safety_stock), 0)::INTEGER AS total_safety_stock,
        COALESCE(SUM(il.available), 0)::INTEGER AS total_available,
        COALESCE(
            SUM(il.available) FILTER (WHERE l.inventory_authority = 'internal_master'),
            0
        )::INTEGER AS internal_available,
        COALESCE(
            SUM(il.available) FILTER (WHERE l.inventory_authority = 'marketplace_managed'),
            0
        )::INTEGER AS marketplace_available
    FROM core.inventory_levels il
    JOIN core.locations l
      ON l.id = il.location_id
     AND l.brand_id = il.brand_id
    WHERE l.is_active = TRUE
    GROUP BY il.brand_id, il.variant_id
),
velocity_30d AS (
    -- Uses ledger sale + component_consumption movements so both standalone SKUs
    -- and 3-model-number assembly components track true trailing 30-day burn rate.
    SELECT
        led.brand_id,
        led.variant_id,
        COALESCE(SUM(ABS(led.quantity_delta)), 0)::INTEGER AS units_consumed_30d
    FROM core.inventory_ledger led
    WHERE led.reason IN ('sale', 'component_consumption')
      AND led.created_at >= NOW() - INTERVAL '30 days'
    GROUP BY led.brand_id, led.variant_id
),
preferred_vendor AS (
    SELECT DISTINCT ON (vs.variant_id)
        vs.variant_id,
        v.id AS vendor_id,
        v.code AS vendor_code,
        v.name AS vendor_name,
        vs.vendor_sku,
        COALESCE(vs.lead_time_days, v.default_lead_time_days, 30)::INTEGER AS lead_time_days,
        vs.moq,
        vs.case_pack_qty,
        vs.unit_cost_cents AS vendor_unit_cost_cents
    FROM core.vendor_skus vs
    JOIN core.vendors v
      ON v.id = vs.vendor_id
     AND v.brand_id = vs.brand_id
    WHERE v.is_active = TRUE
    ORDER BY vs.variant_id, vs.is_preferred DESC, vs.unit_cost_cents ASC
),
metrics AS (
    SELECT
        pv.brand_id,
        b.slug AS brand_slug,
        b.name AS brand_name,
        pv.id AS variant_id,
        pv.sku,
        pv.model_number,
        pv.title AS variant_title,
        pv.variant_type,
        pv.currency,
        pv.current_cogs_cents,
        COALESCE(sbv.total_on_hand, 0) AS total_on_hand,
        COALESCE(sbv.total_reserved, 0) AS total_reserved,
        COALESCE(sbv.total_incoming, 0) AS total_incoming,
        COALESCE(sbv.total_safety_stock, 0) AS total_safety_stock,
        COALESCE(sbv.total_available, 0) AS total_available,
        COALESCE(sbv.internal_available, 0) AS internal_available,
        COALESCE(sbv.marketplace_available, 0) AS marketplace_available,
        COALESCE(vel.units_consumed_30d, 0) AS units_consumed_30d,
        ROUND(COALESCE(vel.units_consumed_30d, 0)::NUMERIC / 30.0, 4) AS avg_daily_units_30d,
        pvend.vendor_id,
        pvend.vendor_code,
        pvend.vendor_name,
        pvend.vendor_sku,
        COALESCE(pvend.lead_time_days, 30) AS lead_time_days,
        COALESCE(pvend.moq, 1) AS moq,
        COALESCE(pvend.case_pack_qty, 1) AS case_pack_qty,
        COALESCE(pvend.vendor_unit_cost_cents, pv.current_cogs_cents) AS reorder_unit_cost_cents,
        CASE
            WHEN COALESCE(vel.units_consumed_30d, 0) > 0
                THEN ROUND(
                    COALESCE(sbv.total_available, 0)::NUMERIC
                    / (vel.units_consumed_30d::NUMERIC / 30.0),
                    1
                )
            ELSE NULL::NUMERIC
        END AS days_of_supply,
        CASE
            WHEN COALESCE(vel.units_consumed_30d, 0) > 0
                THEN ROUND(
                    (COALESCE(sbv.total_available, 0) + COALESCE(sbv.total_incoming, 0))::NUMERIC
                    / (vel.units_consumed_30d::NUMERIC / 30.0),
                    1
                )
            ELSE NULL::NUMERIC
        END AS days_of_supply_with_incoming
    FROM core.product_variants pv
    JOIN core.brands b
      ON b.id = pv.brand_id
    LEFT JOIN stock_by_variant sbv
      ON sbv.brand_id = pv.brand_id
     AND sbv.variant_id = pv.id
    LEFT JOIN velocity_30d vel
      ON vel.brand_id = pv.brand_id
     AND vel.variant_id = pv.id
    LEFT JOIN preferred_vendor pvend
      ON pvend.variant_id = pv.id
    WHERE pv.is_active = TRUE
      AND pv.track_inventory = TRUE
),
evaluated AS (
    SELECT
        m.*,
        (
            (m.days_of_supply IS NOT NULL AND m.days_of_supply < m.lead_time_days)
            OR (m.total_available <= 0 AND m.units_consumed_30d > 0)
        ) AS is_below_lead_time,
        (
            (m.days_of_supply_with_incoming IS NOT NULL AND m.days_of_supply_with_incoming < m.lead_time_days)
            OR (m.total_available <= 0 AND m.total_incoming = 0 AND m.units_consumed_30d > 0)
        ) AS needs_reorder,
        GREATEST(
            CEIL(m.avg_daily_units_30d * (m.lead_time_days + 30))::INTEGER
            - (m.total_available + m.total_incoming),
            0
        ) AS raw_reorder_shortfall
    FROM metrics m
)
SELECT
    ev.brand_id,
    ev.brand_slug,
    ev.brand_name,
    ev.variant_id,
    ev.sku,
    ev.model_number,
    ev.variant_title,
    ev.variant_type,
    ev.currency,
    ev.current_cogs_cents,
    ev.total_on_hand,
    ev.total_reserved,
    ev.total_incoming,
    ev.total_safety_stock,
    ev.total_available,
    ev.internal_available,
    ev.marketplace_available,
    ev.units_consumed_30d,
    ev.avg_daily_units_30d,
    ev.vendor_id,
    ev.vendor_code,
    ev.vendor_name,
    ev.vendor_sku,
    ev.lead_time_days,
    ev.moq,
    ev.case_pack_qty,
    ev.reorder_unit_cost_cents,
    ev.days_of_supply,
    ev.days_of_supply_with_incoming,
    ev.is_below_lead_time,
    ev.needs_reorder,
    CASE
        WHEN ev.total_available <= 0 AND ev.units_consumed_30d > 0 THEN 'out_of_stock'
        WHEN ev.needs_reorder THEN 'critical'
        WHEN ev.is_below_lead_time THEN 'warning'
        ELSE 'healthy'
    END AS alert_severity,
    CASE
        WHEN ev.needs_reorder THEN
            GREATEST(
                ev.moq,
                (
                    CEIL(
                        GREATEST(ev.raw_reorder_shortfall, 1)::NUMERIC
                        / ev.case_pack_qty::NUMERIC
                    )::INTEGER * ev.case_pack_qty
                )
            )
        ELSE 0
    END AS suggested_reorder_qty,
    CASE
        WHEN ev.needs_reorder THEN
            (
                GREATEST(
                    ev.moq,
                    (
                        CEIL(
                            GREATEST(ev.raw_reorder_shortfall, 1)::NUMERIC
                            / ev.case_pack_qty::NUMERIC
                        )::INTEGER * ev.case_pack_qty
                    )
                )::BIGINT * ev.reorder_unit_cost_cents
            )
        ELSE 0::BIGINT
    END AS estimated_reorder_cost_cents,
    (GREATEST(ev.total_on_hand, 0)::BIGINT * ev.current_cogs_cents)::BIGINT AS inventory_value_cents
FROM evaluated ev;

COMMENT ON VIEW analytics.v_inventory_reorder_alerts IS
    'Flags active inventory-tracked SKUs whose days-of-supply falls below preferred vendor lead_time_days, with MOQ/case-pack reorder quantities. Zero PII.';

-- =============================================================================
-- 6. Grant read-only access on analytics views to agent_analyst (and service_role)
-- =============================================================================
GRANT SELECT ON analytics.v_daily_unit_economics TO agent_analyst;
GRANT SELECT ON analytics.v_inventory_reorder_alerts TO agent_analyst;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        GRANT SELECT ON analytics.v_daily_unit_economics TO service_role;
        GRANT SELECT ON analytics.v_inventory_reorder_alerts TO service_role;
    END IF;
END
$$;
