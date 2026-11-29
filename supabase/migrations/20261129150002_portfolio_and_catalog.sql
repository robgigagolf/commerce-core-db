-- Migration 0002: Portfolio Topology & Master Product Catalog
-- Tables: core.brands, core.sales_channels, core.ad_accounts, core.products,
--         core.product_variants, core.bom_components, core.channel_listings

-- 1. Portfolio Brands
CREATE TABLE core.brands (
    id               UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    slug             TEXT        NOT NULL UNIQUE
                                 CHECK (slug ~ '^[a-z0-9][a-z0-9_-]*$'),
    name             TEXT        NOT NULL,
    default_currency CHAR(3)     NOT NULL DEFAULT 'USD',
    timezone         TEXT        NOT NULL DEFAULT 'America/New_York',
    is_active        BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata         JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TRIGGER trg_brands_set_updated_at
    BEFORE UPDATE ON core.brands
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 2. Sales Channels (Storefronts & Marketplaces)
CREATE TABLE core.sales_channels (
    id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id          UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    code              TEXT        NOT NULL,
    name              TEXT        NOT NULL,
    platform          TEXT        NOT NULL
                                  CHECK (platform IN (
                                      'shopify',
                                      'amazon',
                                      'tiktok_shop',
                                      'medusa',
                                      'bigcommerce',
                                      'wholesale'
                                  )),
    external_store_id TEXT,
    currency          CHAR(3)     NOT NULL DEFAULT 'USD',
    country_code      CHAR(2)     NOT NULL DEFAULT 'US',
    is_active         BOOLEAN     NOT NULL DEFAULT TRUE,
    config            JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_sales_channels_brand_code UNIQUE (brand_id, code),
    CONSTRAINT uq_sales_channels_id_brand   UNIQUE (id, brand_id)
);

CREATE INDEX idx_sales_channels_brand_platform
    ON core.sales_channels (brand_id, platform);

CREATE TRIGGER trg_sales_channels_set_updated_at
    BEFORE UPDATE ON core.sales_channels
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 3. Paid Media Ad Accounts
CREATE TABLE core.ad_accounts (
    id                  UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id            UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    platform            TEXT        NOT NULL
                                    CHECK (platform IN (
                                        'meta',
                                        'tiktok_ads',
                                        'google_ads',
                                        'amazon_ads',
                                        'pinterest'
                                    )),
    external_account_id TEXT        NOT NULL,
    account_name        TEXT        NOT NULL,
    currency            CHAR(3)     NOT NULL DEFAULT 'USD',
    is_active           BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata            JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_ad_accounts_brand_platform_ext UNIQUE (brand_id, platform, external_account_id),
    CONSTRAINT uq_ad_accounts_id_brand           UNIQUE (id, brand_id)
);

CREATE INDEX idx_ad_accounts_brand_id
    ON core.ad_accounts (brand_id);

CREATE TRIGGER trg_ad_accounts_set_updated_at
    BEFORE UPDATE ON core.ad_accounts
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 4. Master Products (Parent Container)
CREATE TABLE core.products (
    id           UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id     UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    handle       TEXT        NOT NULL,
    title        TEXT        NOT NULL,
    description  TEXT,
    product_type TEXT,
    status       TEXT        NOT NULL DEFAULT 'draft'
                             CHECK (status IN ('draft', 'active', 'archived')),
    tags         TEXT[]      NOT NULL DEFAULT '{}',
    attributes   JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_products_brand_handle UNIQUE (brand_id, handle),
    CONSTRAINT uq_products_id_brand     UNIQUE (id, brand_id)
);

CREATE INDEX idx_products_brand_status
    ON core.products (brand_id, status);

CREATE TRIGGER trg_products_set_updated_at
    BEFORE UPDATE ON core.products
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 5. Product Variants (Canonical SKU Level, Attributes & Assembly Types)
CREATE TABLE core.product_variants (
    id                 UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id           UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    product_id         UUID        NOT NULL,
    sku                TEXT        NOT NULL,
    model_number       TEXT,
    barcode            TEXT,
    title              TEXT        NOT NULL,
    option_values      JSONB       NOT NULL DEFAULT '{}'::jsonb,
    variant_type       TEXT        NOT NULL DEFAULT 'simple'
                                   CHECK (variant_type IN (
                                       'simple',
                                       'component',
                                       'bundle',
                                       'configurable'
                                   )),
    currency           CHAR(3)     NOT NULL DEFAULT 'USD',
    msrp_cents         BIGINT      CHECK (msrp_cents IS NULL OR msrp_cents >= 0),
    current_cogs_cents BIGINT      NOT NULL DEFAULT 0
                                   CHECK (current_cogs_cents >= 0),
    weight_grams       INTEGER     CHECK (weight_grams IS NULL OR weight_grams >= 0),
    track_inventory    BOOLEAN     NOT NULL DEFAULT TRUE,
    is_active          BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata           JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_product_variants_brand_sku UNIQUE (brand_id, sku),
    CONSTRAINT uq_product_variants_id_brand  UNIQUE (id, brand_id),
    CONSTRAINT fk_product_variants_product
        FOREIGN KEY (product_id, brand_id)
        REFERENCES core.products (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_product_variants_brand_product
    ON core.product_variants (brand_id, product_id);

CREATE INDEX idx_product_variants_brand_model_number
    ON core.product_variants (brand_id, model_number)
    WHERE model_number IS NOT NULL;

CREATE INDEX idx_product_variants_brand_barcode
    ON core.product_variants (brand_id, barcode)
    WHERE barcode IS NOT NULL;

CREATE INDEX idx_product_variants_option_values_gin
    ON core.product_variants USING gin (option_values);

CREATE TRIGGER trg_product_variants_set_updated_at
    BEFORE UPDATE ON core.product_variants
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 6. Static Bill of Materials (BOM) for Bundles & Standard Assemblies
CREATE TABLE core.bom_components (
    id                   UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id             UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    parent_variant_id    UUID        NOT NULL,
    component_variant_id UUID        NOT NULL,
    quantity_required    INTEGER     NOT NULL CHECK (quantity_required > 0),
    sort_order           SMALLINT    NOT NULL DEFAULT 0,
    notes                TEXT,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_bom_no_self_reference      CHECK (parent_variant_id <> component_variant_id),
    CONSTRAINT uq_bom_parent_component        UNIQUE (parent_variant_id, component_variant_id),
    CONSTRAINT fk_bom_parent_variant
        FOREIGN KEY (parent_variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_bom_component_variant
        FOREIGN KEY (component_variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_bom_components_brand_component
    ON core.bom_components (brand_id, component_variant_id);

CREATE TRIGGER trg_bom_components_set_updated_at
    BEFORE UPDATE ON core.bom_components
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 7. Channel Listings (Shopify, Amazon FBA/FBM, TikTok Shop, etc.)
CREATE TABLE core.channel_listings (
    id                     UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id               UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    channel_id             UUID        NOT NULL,
    variant_id             UUID        NOT NULL,
    external_product_id    TEXT,
    external_variant_id    TEXT,
    external_sku           TEXT,
    asin                   TEXT,
    fnsku                  TEXT,
    fulfillment_channel    TEXT        CHECK (fulfillment_channel IS NULL OR fulfillment_channel IN (
                                           'FBM',
                                           'FBA',
                                           'FBT',
                                           'MERCHANT'
                                       )),
    listing_title          TEXT,
    status                 TEXT        NOT NULL DEFAULT 'active'
                                       CHECK (status IN (
                                           'draft',
                                           'active',
                                           'paused',
                                           'archived',
                                           'suppressed'
                                       )),
    currency               CHAR(3)     NOT NULL DEFAULT 'USD',
    price_cents_override   BIGINT      CHECK (price_cents_override IS NULL OR price_cents_override >= 0),
    compare_at_price_cents BIGINT      CHECK (compare_at_price_cents IS NULL OR compare_at_price_cents >= 0),
    safety_stock_override  INTEGER     CHECK (safety_stock_override IS NULL OR safety_stock_override >= 0),
    sync_inventory         BOOLEAN     NOT NULL DEFAULT TRUE,
    compliance_metadata    JSONB       NOT NULL DEFAULT '{}'::jsonb,
    raw_payload            JSONB       NOT NULL DEFAULT '{}'::jsonb,
    last_synced_at         TIMESTAMPTZ,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- Amazon FBA stock is marketplace-managed; outbound inventory push must stay disabled.
    CONSTRAINT chk_channel_listings_fba_no_outbound_sync
        CHECK (fulfillment_channel IS DISTINCT FROM 'FBA' OR sync_inventory = FALSE),
    CONSTRAINT uq_channel_listings_channel_variant_fc
        UNIQUE NULLS NOT DISTINCT (channel_id, variant_id, fulfillment_channel),
    CONSTRAINT fk_channel_listings_channel
        FOREIGN KEY (channel_id, brand_id)
        REFERENCES core.sales_channels (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_channel_listings_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE UNIQUE INDEX idx_channel_listings_channel_ext_variant
    ON core.channel_listings (channel_id, external_variant_id)
    WHERE external_variant_id IS NOT NULL;

CREATE UNIQUE INDEX idx_channel_listings_channel_ext_sku
    ON core.channel_listings (channel_id, external_sku)
    WHERE external_sku IS NOT NULL;

CREATE UNIQUE INDEX idx_channel_listings_channel_fnsku
    ON core.channel_listings (channel_id, fnsku)
    WHERE fnsku IS NOT NULL;

CREATE INDEX idx_channel_listings_brand_variant
    ON core.channel_listings (brand_id, variant_id);

CREATE INDEX idx_channel_listings_brand_asin
    ON core.channel_listings (brand_id, asin)
    WHERE asin IS NOT NULL;

CREATE TRIGGER trg_channel_listings_set_updated_at
    BEFORE UPDATE ON core.channel_listings
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();
