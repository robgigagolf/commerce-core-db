-- Migration 0007: Warehouse Operations & Reorder Alerts v2
-- Forward-only schema additions to support internal product families, bin locations,
-- explicit reorder points, variant ordering/discontinuation flags, per-SKU target
-- cover days, and prior-year forward demand comparisons in analytics.

-- =============================================================================
-- 1. core.products: internal product_code & nullable storefront handle
-- =============================================================================
ALTER TABLE core.products
    ADD COLUMN product_code TEXT;

CREATE UNIQUE INDEX idx_products_brand_product_code
    ON core.products (brand_id, product_code)
    WHERE product_code IS NOT NULL;

ALTER TABLE core.products
    ALTER COLUMN handle DROP NOT NULL;

ALTER TABLE core.products
    DROP CONSTRAINT uq_products_brand_handle;

CREATE UNIQUE INDEX idx_products_brand_handle
    ON core.products (brand_id, handle)
    WHERE handle IS NOT NULL;

-- =============================================================================
-- 2. core.product_variants: display/pick sort_order & do_not_order flag
-- =============================================================================
ALTER TABLE core.product_variants
    ADD COLUMN sort_order   SMALLINT NOT NULL DEFAULT 0,
    ADD COLUMN do_not_order BOOLEAN  NOT NULL DEFAULT FALSE;

-- =============================================================================
-- 3. core.inventory_levels: warehouse bin_location & manual reorder_point
-- =============================================================================
ALTER TABLE core.inventory_levels
    ADD COLUMN bin_location  TEXT,
    ADD COLUMN reorder_point INTEGER NOT NULL DEFAULT 0
                             CHECK (reorder_point >= 0);

-- =============================================================================
-- 4. core.vendor_skus: per-SKU target_cover_days buffer
-- =============================================================================
ALTER TABLE core.vendor_skus
    ADD COLUMN target_cover_days INTEGER NOT NULL DEFAULT 30
                                 CHECK (target_cover_days > 0);

-- =============================================================================
-- 5. Upgrade analytics.v_inventory_reorder_alerts (Zero PII)
--    DROP + CREATE cleanly to add new columns, then re-apply strict grants.
-- =============================================================================
DROP VIEW IF EXISTS analytics.v_inventory_reorder_alerts;

CREATE VIEW analytics.v_inventory_reorder_alerts AS
WITH stock_by_variant AS (
    SELECT
        il.brand_id,
        il.variant_id,
        COALESCE(SUM(il.on_hand), 0)::INTEGER AS total_on_hand,
        COALESCE(SUM(il.reserved), 0)::INTEGER AS total_reserved,
        COALESCE(SUM(il.incoming), 0)::INTEGER AS total_incoming,
        COALESCE(SUM(il.safety_stock), 0)::INTEGER AS total_safety_stock,
        COALESCE(SUM(il.available), 0)::INTEGER AS total_available,
        COALESCE(SUM(il.reorder_point), 0)::INTEGER AS total_reorder_point,
        COALESCE(
            SUM(il.available) FILTER (WHERE l.inventory_authority = 'internal_master'),
            0
        )::INTEGER AS internal_available,
        COALESCE(
            SUM(il.available) FILTER (WHERE l.inventory_authority = 'marketplace_managed'),
            0
        )::INTEGER AS marketplace_available,
        (
            ARRAY_AGG(il.bin_location ORDER BY l.code ASC)
                FILTER (
                    WHERE l.inventory_authority = 'internal_master'
                      AND il.bin_location IS NOT NULL
                )
        )[1] AS primary_bin_location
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
        vs.target_cover_days,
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
        pv.sort_order,
        pv.do_not_order,
        pv.currency,
        pv.current_cogs_cents,
        sbv.primary_bin_location,
        COALESCE(sbv.total_on_hand, 0) AS total_on_hand,
        COALESCE(sbv.total_reserved, 0) AS total_reserved,
        COALESCE(sbv.total_incoming, 0) AS total_incoming,
        COALESCE(sbv.total_safety_stock, 0) AS total_safety_stock,
        COALESCE(sbv.total_available, 0) AS total_available,
        COALESCE(sbv.total_reorder_point, 0) AS total_reorder_point,
        COALESCE(sbv.internal_available, 0) AS internal_available,
        COALESCE(sbv.marketplace_available, 0) AS marketplace_available,
        COALESCE(vel.units_consumed_30d, 0) AS units_consumed_30d,
        ROUND(COALESCE(vel.units_consumed_30d, 0)::NUMERIC / 30.0, 4) AS avg_daily_units_30d,
        COALESCE(pyf.prior_year_forward_units, 0) AS prior_year_forward_units,
        CASE
            WHEN COALESCE(pvend.lead_time_days, 30) > 0
                THEN ROUND(
                    COALESCE(pyf.prior_year_forward_units, 0)::NUMERIC
                    / COALESCE(pvend.lead_time_days, 30)::NUMERIC,
                    4
                )
            ELSE 0::NUMERIC
        END AS prior_year_daily_units,
        pvend.vendor_id,
        pvend.vendor_code,
        pvend.vendor_name,
        pvend.vendor_sku,
        COALESCE(pvend.lead_time_days, 30) AS lead_time_days,
        COALESCE(pvend.target_cover_days, 30) AS target_cover_days,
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
    LEFT JOIN LATERAL (
        SELECT
            COALESCE(SUM(ABS(led.quantity_delta)), 0)::INTEGER AS prior_year_forward_units
        FROM core.inventory_ledger led
        WHERE led.brand_id = pv.brand_id
          AND led.variant_id = pv.id
          AND led.reason IN ('sale', 'component_consumption')
          AND led.created_at >= (NOW() - INTERVAL '1 year')
          AND led.created_at < (
              NOW() - INTERVAL '1 year'
              + make_interval(days => COALESCE(pvend.lead_time_days, 30))
          )
    ) pyf ON TRUE
    WHERE pv.is_active = TRUE
      AND pv.track_inventory = TRUE
),
evaluated AS (
    SELECT
        m.*,
        (
            (m.days_of_supply IS NOT NULL AND m.days_of_supply < m.lead_time_days)
            OR (m.total_available <= 0 AND m.units_consumed_30d > 0)
            OR (m.total_reorder_point > 0 AND m.total_available <= m.total_reorder_point)
        ) AS is_below_lead_time,
        CASE
            WHEN m.do_not_order THEN FALSE
            ELSE (
                (m.days_of_supply_with_incoming IS NOT NULL AND m.days_of_supply_with_incoming < m.lead_time_days)
                OR (m.total_available <= 0 AND m.total_incoming = 0 AND m.units_consumed_30d > 0)
                OR (m.total_reorder_point > 0 AND (m.total_available + m.total_incoming) <= m.total_reorder_point)
            )
        END AS needs_reorder,
        GREATEST(
            GREATEST(
                CEIL(m.avg_daily_units_30d * (m.lead_time_days + m.target_cover_days))::INTEGER,
                m.total_reorder_point
            ) - (m.total_available + m.total_incoming),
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
    ev.sort_order,
    ev.do_not_order,
    ev.currency,
    ev.current_cogs_cents,
    ev.primary_bin_location,
    ev.total_on_hand,
    ev.total_reserved,
    ev.total_incoming,
    ev.total_safety_stock,
    ev.total_available,
    ev.total_reorder_point,
    ev.internal_available,
    ev.marketplace_available,
    ev.units_consumed_30d,
    ev.avg_daily_units_30d,
    ev.prior_year_forward_units,
    ev.prior_year_daily_units,
    ev.vendor_id,
    ev.vendor_code,
    ev.vendor_name,
    ev.vendor_sku,
    ev.lead_time_days,
    ev.target_cover_days,
    ev.moq,
    ev.case_pack_qty,
    ev.reorder_unit_cost_cents,
    ev.days_of_supply,
    ev.days_of_supply_with_incoming,
    ev.is_below_lead_time,
    ev.needs_reorder,
    CASE
        WHEN ev.do_not_order THEN 'do_not_order'
        WHEN ev.total_available <= 0 AND (ev.units_consumed_30d > 0 OR ev.total_reorder_point > 0) THEN 'out_of_stock'
        WHEN ev.needs_reorder THEN 'critical'
        WHEN ev.is_below_lead_time THEN 'warning'
        ELSE 'healthy'
    END AS alert_severity,
    CASE
        WHEN ev.do_not_order THEN 0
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
        WHEN ev.do_not_order THEN 0::BIGINT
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
    'Flags active inventory-tracked SKUs needing reorder based on velocity/lead time or explicit reorder_point, factoring in do_not_order, target_cover_days, bin locations, and prior-year forward demand. Zero PII.';

-- Re-apply strict privilege boundaries after DROP/CREATE VIEW
REVOKE ALL ON analytics.v_inventory_reorder_alerts FROM PUBLIC;

GRANT SELECT ON analytics.v_inventory_reorder_alerts TO agent_analyst;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON analytics.v_inventory_reorder_alerts FROM anon;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE ALL ON analytics.v_inventory_reorder_alerts FROM authenticated;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        GRANT SELECT ON analytics.v_inventory_reorder_alerts TO service_role;
    END IF;
END
$$;
