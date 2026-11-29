-- Idempotent local development seed data for MitFit (Phase 1)
-- Safe to run repeatedly via `supabase db reset` or direct psql execution.

BEGIN;

-- =============================================================================
-- 1. Brand: MitFit
-- =============================================================================
INSERT INTO core.brands (
    id,
    slug,
    name,
    default_currency,
    timezone,
    is_active,
    metadata
)
VALUES (
    '11111111-1111-4111-8111-111111111101',
    'mitfit',
    'MitFit',
    'USD',
    'America/New_York',
    TRUE,
    '{"phase": 1, "segment": "activewear"}'::jsonb
)
ON CONFLICT (slug) DO UPDATE
SET name             = EXCLUDED.name,
    default_currency = EXCLUDED.default_currency,
    timezone         = EXCLUDED.timezone,
    is_active        = EXCLUDED.is_active;

-- =============================================================================
-- 2. Sales Channels: Shopify + Amazon
-- =============================================================================
INSERT INTO core.sales_channels (
    id,
    brand_id,
    code,
    name,
    platform,
    external_store_id,
    currency,
    country_code,
    is_active,
    config
)
VALUES
    (
        '22222222-2222-4222-8222-222222222201',
        '11111111-1111-4111-8111-111111111101',
        'mitfit-shopify-us',
        'MitFit Shopify US',
        'shopify',
        'mitfit.myshopify.com',
        'USD',
        'US',
        TRUE,
        '{"api_version": "2026-01"}'::jsonb
    ),
    (
        '22222222-2222-4222-8222-222222222202',
        '11111111-1111-4111-8111-111111111101',
        'mitfit-amazon-us',
        'MitFit Amazon US',
        'amazon',
        'ATVPDKIKX0DER',
        'USD',
        'US',
        TRUE,
        '{"marketplace_id": "ATVPDKIKX0DER", "region": "NA"}'::jsonb
    )
ON CONFLICT (brand_id, code) DO UPDATE
SET name              = EXCLUDED.name,
    external_store_id = EXCLUDED.external_store_id,
    is_active         = EXCLUDED.is_active;

-- =============================================================================
-- 3. Locations: 1 internal_master warehouse + 1 marketplace_managed Amazon FBA
-- =============================================================================
INSERT INTO core.locations (
    id,
    brand_id,
    code,
    name,
    location_type,
    inventory_authority,
    external_location_id,
    country_code,
    region_code,
    is_active,
    metadata
)
VALUES
    (
        '33333333-3333-4333-8333-333333333301',
        '11111111-1111-4111-8111-111111111101',
        'mitfit-wh-01',
        'MitFit Primary Warehouse (US East)',
        'warehouse',
        'internal_master',
        'shopify-loc-primary-01',
        'US',
        'NJ',
        TRUE,
        '{"fulfills": ["shopify", "amazon_fbm"]}'::jsonb
    ),
    (
        '33333333-3333-4333-8333-333333333302',
        '11111111-1111-4111-8111-111111111101',
        'mitfit-fba-us',
        'Amazon FBA US Network',
        'marketplace_fba',
        'marketplace_managed',
        'AMAZON_NA_FBA',
        'US',
        NULL,
        TRUE,
        '{"fulfills": ["amazon_fba"]}'::jsonb
    )
ON CONFLICT (brand_id, code) DO UPDATE
SET name                = EXCLUDED.name,
    location_type       = EXCLUDED.location_type,
    inventory_authority = EXCLUDED.inventory_authority,
    is_active           = EXCLUDED.is_active;

-- =============================================================================
-- 4. Sample Vendor
-- =============================================================================
INSERT INTO core.vendors (
    id,
    brand_id,
    code,
    name,
    contact_name,
    contact_email,
    payment_terms,
    default_lead_time_days,
    currency,
    is_active,
    notes
)
VALUES (
    '44444444-4444-4444-8444-444444444401',
    '11111111-1111-4111-8111-111111111101',
    'VND-APEX-APPAREL',
    'Apex Performance Manufacturing',
    'Operations Desk',
    'orders@apex-mfg.example.com',
    '30% Deposit / 70% Net 30',
    28,
    'USD',
    TRUE,
    'Primary MitFit technical apparel supplier.'
)
ON CONFLICT (brand_id, code) DO UPDATE
SET name                   = EXCLUDED.name,
    default_lead_time_days = EXCLUDED.default_lead_time_days,
    is_active              = EXCLUDED.is_active;

-- =============================================================================
-- 5. Master Product & Two Sample SKUs
-- =============================================================================
INSERT INTO core.products (
    id,
    brand_id,
    handle,
    title,
    description,
    product_type,
    status,
    tags,
    attributes
)
VALUES (
    '55555555-5555-4555-8555-555555555501',
    '11111111-1111-4111-8111-111111111101',
    'mitfit-core-compression-tee',
    'MitFit Core Compression Tee',
    'Four-way stretch moisture-wicking training shirt engineered for high-output sessions.',
    'Apparel / Tops',
    'active',
    ARRAY['training', 'compression', 'core'],
    '{"fabric": "84% Nylon / 16% Elastane", "gsm": 195}'::jsonb
)
ON CONFLICT (brand_id, handle) WHERE handle IS NOT NULL DO UPDATE
SET title      = EXCLUDED.title,
    status     = EXCLUDED.status,
    attributes = EXCLUDED.attributes;

INSERT INTO core.product_variants (
    id,
    brand_id,
    product_id,
    sku,
    model_number,
    barcode,
    title,
    option_values,
    variant_type,
    currency,
    msrp_cents,
    current_cogs_cents,
    weight_grams,
    track_inventory,
    is_active
)
VALUES
    (
        '66666666-6666-4666-8666-666666666601',
        '11111111-1111-4111-8111-111111111101',
        '55555555-5555-4555-8555-555555555501',
        'MF-TEE-NVY-M',
        'MF-1001-NVY-M',
        '0850001001012',
        'MitFit Core Compression Tee - Navy / M',
        '{"color": "Navy", "size": "M", "style": "Fitted"}'::jsonb,
        'simple',
        'USD',
        4800,
        1150,
        210,
        TRUE,
        TRUE
    ),
    (
        '66666666-6666-4666-8666-666666666602',
        '11111111-1111-4111-8111-111111111101',
        '55555555-5555-4555-8555-555555555501',
        'MF-TEE-BLK-L',
        'MF-1001-BLK-L',
        '0850001001029',
        'MitFit Core Compression Tee - Black / L',
        '{"color": "Black", "size": "L", "style": "Fitted"}'::jsonb,
        'simple',
        'USD',
        4800,
        1150,
        225,
        TRUE,
        TRUE
    )
ON CONFLICT (brand_id, sku) DO UPDATE
SET model_number   = EXCLUDED.model_number,
    title          = EXCLUDED.title,
    option_values  = EXCLUDED.option_values,
    msrp_cents     = EXCLUDED.msrp_cents,
    weight_grams   = EXCLUDED.weight_grams,
    is_active      = EXCLUDED.is_active;

-- =============================================================================
-- 6. Vendor SKU Mappings
-- =============================================================================
INSERT INTO core.vendor_skus (
    id,
    brand_id,
    vendor_id,
    variant_id,
    vendor_sku,
    currency,
    unit_cost_cents,
    moq,
    case_pack_qty,
    lead_time_days,
    is_preferred
)
VALUES
    (
        '77777777-7777-4777-8777-777777777701',
        '11111111-1111-4111-8111-111111111101',
        '44444444-4444-4444-8444-444444444401',
        '66666666-6666-4666-8666-666666666601',
        'APX-CT100-NVY-M',
        'USD',
        1150,
        100,
        25,
        28,
        TRUE
    ),
    (
        '77777777-7777-4777-8777-777777777702',
        '11111111-1111-4111-8111-111111111101',
        '44444444-4444-4444-8444-444444444401',
        '66666666-6666-4666-8666-666666666602',
        'APX-CT100-BLK-L',
        'USD',
        1150,
        100,
        25,
        28,
        TRUE
    )
ON CONFLICT (vendor_id, variant_id) DO UPDATE
SET vendor_sku      = EXCLUDED.vendor_sku,
    unit_cost_cents = EXCLUDED.unit_cost_cents,
    moq             = EXCLUDED.moq,
    case_pack_qty   = EXCLUDED.case_pack_qty,
    lead_time_days  = EXCLUDED.lead_time_days,
    is_preferred    = EXCLUDED.is_preferred;

-- =============================================================================
-- 7. Channel Listings (Shopify + Amazon FBM + Amazon FBA)
-- =============================================================================
INSERT INTO core.channel_listings (
    id,
    brand_id,
    channel_id,
    variant_id,
    external_product_id,
    external_variant_id,
    external_sku,
    asin,
    fnsku,
    fulfillment_channel,
    listing_title,
    status,
    currency,
    price_cents_override,
    safety_stock_override,
    sync_inventory,
    raw_payload
)
VALUES
    -- Shopify listings (outbound sync enabled)
    (
        '88888888-8888-4888-8888-888888888801',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222201',
        '66666666-6666-4666-8666-666666666601',
        'gid://shopify/Product/9001000001',
        'gid://shopify/ProductVariant/45001000001',
        'MF-TEE-NVY-M',
        NULL,
        NULL,
        NULL,
        'MitFit Core Compression Tee - Navy / M',
        'active',
        'USD',
        4800,
        2,
        TRUE,
        '{"source": "seed", "platform": "shopify"}'::jsonb
    ),
    (
        '88888888-8888-4888-8888-888888888802',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222201',
        '66666666-6666-4666-8666-666666666602',
        'gid://shopify/Product/9001000001',
        'gid://shopify/ProductVariant/45001000002',
        'MF-TEE-BLK-L',
        NULL,
        NULL,
        NULL,
        'MitFit Core Compression Tee - Black / L',
        'active',
        'USD',
        4800,
        2,
        TRUE,
        '{"source": "seed", "platform": "shopify"}'::jsonb
    ),
    -- Amazon FBM backup listings (outbound sync enabled with extra marketplace buffer)
    (
        '88888888-8888-4888-8888-888888888803',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222202',
        '66666666-6666-4666-8666-666666666601',
        NULL,
        NULL,
        'MF-TEE-NVY-M-FBM',
        'B0MITFIT01',
        NULL,
        'FBM',
        'MitFit Core Compression Training Shirt (Navy, Medium)',
        'active',
        'USD',
        4999,
        5,
        TRUE,
        '{"source": "seed", "platform": "amazon", "fulfillment": "FBM"}'::jsonb
    ),
    (
        '88888888-8888-4888-8888-888888888804',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222202',
        '66666666-6666-4666-8666-666666666602',
        NULL,
        NULL,
        'MF-TEE-BLK-L-FBM',
        'B0MITFIT02',
        NULL,
        'FBM',
        'MitFit Core Compression Training Shirt (Black, Large)',
        'active',
        'USD',
        4999,
        5,
        TRUE,
        '{"source": "seed", "platform": "amazon", "fulfillment": "FBM"}'::jsonb
    ),
    -- Amazon FBA listings (marketplace-managed; sync_inventory = FALSE)
    (
        '88888888-8888-4888-8888-888888888805',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222202',
        '66666666-6666-4666-8666-666666666601',
        NULL,
        NULL,
        'MF-TEE-NVY-M-FBA',
        'B0MITFIT01',
        'X001MITFIT01',
        'FBA',
        'MitFit Core Compression Training Shirt (Navy, Medium)',
        'active',
        'USD',
        4999,
        NULL,
        FALSE,
        '{"source": "seed", "platform": "amazon", "fulfillment": "FBA"}'::jsonb
    ),
    (
        '88888888-8888-4888-8888-888888888806',
        '11111111-1111-4111-8111-111111111101',
        '22222222-2222-4222-8222-222222222202',
        '66666666-6666-4666-8666-666666666602',
        NULL,
        NULL,
        'MF-TEE-BLK-L-FBA',
        'B0MITFIT02',
        'X001MITFIT02',
        'FBA',
        'MitFit Core Compression Training Shirt (Black, Large)',
        'active',
        'USD',
        4999,
        NULL,
        FALSE,
        '{"source": "seed", "platform": "amazon", "fulfillment": "FBA"}'::jsonb
    )
ON CONFLICT ON CONSTRAINT uq_channel_listings_channel_variant_fc DO UPDATE
SET price_cents_override  = EXCLUDED.price_cents_override,
    safety_stock_override = EXCLUDED.safety_stock_override,
    status                = EXCLUDED.status;

-- =============================================================================
-- 8. Initial Stock Movements via Atomic Idempotent Function
--    Re-running seed.sql hits ON CONFLICT (idempotency_key) DO NOTHING cleanly.
-- =============================================================================

-- Warehouse opening stock (internal_master -> enqueues outbox for Shopify & Amazon FBM)
SELECT * FROM core.record_inventory_movement(
    p_brand_id        => '11111111-1111-4111-8111-111111111101',
    p_variant_id      => '66666666-6666-4666-8666-666666666601',
    p_location_id     => '33333333-3333-4333-8333-333333333301',
    p_quantity_delta  => 150,
    p_reason          => 'cycle_count',
    p_idempotency_key => 'seed:mitfit:opening:wh01:MF-TEE-NVY-M',
    p_unit_cost_cents => 1150,
    p_notes           => 'Initial local seed stock — MitFit Primary Warehouse',
    p_created_by      => 'seed.sql'
);

SELECT * FROM core.record_inventory_movement(
    p_brand_id        => '11111111-1111-4111-8111-111111111101',
    p_variant_id      => '66666666-6666-4666-8666-666666666602',
    p_location_id     => '33333333-3333-4333-8333-333333333301',
    p_quantity_delta  => 120,
    p_reason          => 'cycle_count',
    p_idempotency_key => 'seed:mitfit:opening:wh01:MF-TEE-BLK-L',
    p_unit_cost_cents => 1150,
    p_notes           => 'Initial local seed stock — MitFit Primary Warehouse',
    p_created_by      => 'seed.sql'
);

-- Amazon FBA opening stock (marketplace_managed -> enqueues ZERO outbox rows)
SELECT * FROM core.record_inventory_movement(
    p_brand_id        => '11111111-1111-4111-8111-111111111101',
    p_variant_id      => '66666666-6666-4666-8666-666666666601',
    p_location_id     => '33333333-3333-4333-8333-333333333302',
    p_quantity_delta  => 80,
    p_reason          => 'fba_reconciliation',
    p_idempotency_key => 'seed:mitfit:opening:fba:MF-TEE-NVY-M',
    p_unit_cost_cents => 1150,
    p_notes           => 'Initial local seed stock — Amazon FBA US',
    p_created_by      => 'seed.sql'
);

SELECT * FROM core.record_inventory_movement(
    p_brand_id        => '11111111-1111-4111-8111-111111111101',
    p_variant_id      => '66666666-6666-4666-8666-666666666602',
    p_location_id     => '33333333-3333-4333-8333-333333333302',
    p_quantity_delta  => 65,
    p_reason          => 'fba_reconciliation',
    p_idempotency_key => 'seed:mitfit:opening:fba:MF-TEE-BLK-L',
    p_unit_cost_cents => 1150,
    p_notes           => 'Initial local seed stock — Amazon FBA US',
    p_created_by      => 'seed.sql'
);

COMMIT;
