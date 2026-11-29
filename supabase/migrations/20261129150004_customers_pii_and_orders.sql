-- Migration 0004: Anonymized Customers, Isolated PII Vault, Unified Orders & Fulfillments
-- Tables: core.customers, core.customer_channel_identities, pii.customer_profiles,
--         core.orders, core.order_items, core.order_item_components, core.fulfillments

-- 1. Anonymized Customers (Analytical Anchor — Zero PII)
CREATE TABLE core.customers (
    id               UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id         UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    -- Lowercase hex SHA-256 of normalized email; NULL allowed for masked Amazon/TikTok buyers
    email_hash       TEXT        CHECK (email_hash IS NULL OR email_hash ~ '^[0-9a-f]{64}$'),
    country_code     CHAR(2),
    region_code      TEXT,
    marketing_opt_in BOOLEAN     NOT NULL DEFAULT FALSE,
    first_order_at   TIMESTAMPTZ,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_customers_id_brand UNIQUE (id, brand_id)
);

CREATE UNIQUE INDEX idx_customers_brand_email_hash
    ON core.customers (brand_id, email_hash)
    WHERE email_hash IS NOT NULL;

CREATE INDEX idx_customers_brand_first_order
    ON core.customers (brand_id, first_order_at DESC);

CREATE TRIGGER trg_customers_set_updated_at
    BEFORE UPDATE ON core.customers
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 2. Customer Channel Identities (Maps canonical customer_id to platform buyer IDs)
CREATE TABLE core.customer_channel_identities (
    id                   UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id             UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    customer_id          UUID        NOT NULL,
    channel_id           UUID        NOT NULL,
    external_customer_id TEXT        NOT NULL,
    raw_payload          JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_customer_channel_identities_channel_ext UNIQUE (channel_id, external_customer_id),
    CONSTRAINT fk_customer_channel_identities_customer
        FOREIGN KEY (customer_id, brand_id)
        REFERENCES core.customers (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_customer_channel_identities_channel
        FOREIGN KEY (channel_id, brand_id)
        REFERENCES core.sales_channels (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_customer_channel_identities_brand_customer
    ON core.customer_channel_identities (brand_id, customer_id);

CREATE TRIGGER trg_customer_channel_identities_set_updated_at
    BEFORE UPDATE ON core.customer_channel_identities
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 3. Locked Customer PII Vault (Strictly isolated in pii schema)
-- Wiping PII columns and setting erased_at satisfies GDPR/CCPA erasure without
-- breaking historical revenue, COGS, or CAC analytics in core/analytics.
CREATE TABLE pii.customer_profiles (
    customer_id           UUID        PRIMARY KEY,
    brand_id              UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    full_name             TEXT,
    email                 TEXT,
    phone                 TEXT,
    default_shipping_addr JSONB,
    default_billing_addr  JSONB,
    consent_updated_at    TIMESTAMPTZ,
    erased_at             TIMESTAMPTZ,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT fk_customer_profiles_customer
        FOREIGN KEY (customer_id, brand_id)
        REFERENCES core.customers (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT chk_customer_profiles_erasure_clean
        CHECK (
            erased_at IS NULL
            OR (
                full_name IS NULL
                AND email IS NULL
                AND phone IS NULL
                AND default_shipping_addr IS NULL
                AND default_billing_addr IS NULL
            )
        )
);

CREATE INDEX idx_customer_profiles_brand_id
    ON pii.customer_profiles (brand_id);

CREATE TRIGGER trg_customer_profiles_set_updated_at
    BEFORE UPDATE ON pii.customer_profiles
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 4. Unified Orders (Normalized Across Shopify, Amazon, TikTok Shop & Future Channels)
-- Rule 7: Zero payment card data (no PAN, CVV, or payment tokens).
CREATE TABLE core.orders (
    id                      UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id                UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    channel_id              UUID        NOT NULL,
    customer_id             UUID,
    external_order_id       TEXT        NOT NULL,
    order_number            TEXT,
    order_status            TEXT        NOT NULL DEFAULT 'open'
                                        CHECK (order_status IN (
                                            'pending',
                                            'open',
                                            'paid',
                                            'partially_fulfilled',
                                            'fulfilled',
                                            'cancelled',
                                            'refunded',
                                            'partially_refunded'
                                        )),
    financial_status        TEXT        NOT NULL DEFAULT 'pending'
                                        CHECK (financial_status IN (
                                            'pending',
                                            'authorized',
                                            'paid',
                                            'partially_refunded',
                                            'refunded',
                                            'voided'
                                        )),
    fulfillment_status      TEXT        NOT NULL DEFAULT 'unfulfilled'
                                        CHECK (fulfillment_status IN (
                                            'unfulfilled',
                                            'partially_fulfilled',
                                            'fulfilled',
                                            'restocked',
                                            'cancelled'
                                        )),
    currency                CHAR(3)     NOT NULL DEFAULT 'USD',
    subtotal_cents          BIGINT      NOT NULL DEFAULT 0 CHECK (subtotal_cents >= 0),
    discount_cents          BIGINT      NOT NULL DEFAULT 0 CHECK (discount_cents >= 0),
    shipping_charged_cents  BIGINT      NOT NULL DEFAULT 0 CHECK (shipping_charged_cents >= 0),
    tax_cents               BIGINT      NOT NULL DEFAULT 0 CHECK (tax_cents >= 0),
    total_cents             BIGINT      NOT NULL DEFAULT 0 CHECK (total_cents >= 0),
    refunded_cents          BIGINT      NOT NULL DEFAULT 0 CHECK (refunded_cents >= 0),
    payment_gateway         TEXT,
    payment_transaction_ref TEXT,
    processing_fee_cents    BIGINT      NOT NULL DEFAULT 0 CHECK (processing_fee_cents >= 0),
    platform_fee_cents      BIGINT      NOT NULL DEFAULT 0 CHECK (platform_fee_cents >= 0),
    is_first_order          BOOLEAN     NOT NULL DEFAULT FALSE,
    utm_source              TEXT,
    utm_medium              TEXT,
    utm_campaign            TEXT,
    utm_content             TEXT,
    utm_term                TEXT,
    ordered_at              TIMESTAMPTZ NOT NULL,
    cancelled_at            TIMESTAMPTZ,
    raw_payload             JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_orders_channel_external_order UNIQUE (channel_id, external_order_id),
    CONSTRAINT uq_orders_id_brand               UNIQUE (id, brand_id),
    CONSTRAINT fk_orders_channel
        FOREIGN KEY (channel_id, brand_id)
        REFERENCES core.sales_channels (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_orders_customer
        FOREIGN KEY (customer_id, brand_id)
        REFERENCES core.customers (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_orders_brand_ordered_at
    ON core.orders (brand_id, ordered_at DESC);

CREATE INDEX idx_orders_brand_channel_ordered_at
    ON core.orders (brand_id, channel_id, ordered_at DESC);

CREATE INDEX idx_orders_brand_customer
    ON core.orders (brand_id, customer_id)
    WHERE customer_id IS NOT NULL;

CREATE TRIGGER trg_orders_set_updated_at
    BEFORE UPDATE ON core.orders
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 5. Order Items (Immutable Purchase-Time Snapshots + Custom Build Configuration)
CREATE TABLE core.order_items (
    id                    UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id              UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    order_id              UUID        NOT NULL,
    variant_id            UUID,
    external_line_item_id TEXT,
    sku_snapshot          TEXT        NOT NULL,
    title_snapshot        TEXT        NOT NULL,
    quantity              INTEGER     NOT NULL CHECK (quantity > 0),
    currency              CHAR(3)     NOT NULL DEFAULT 'USD',
    unit_price_cents      BIGINT      NOT NULL CHECK (unit_price_cents >= 0),
    line_discount_cents   BIGINT      NOT NULL DEFAULT 0 CHECK (line_discount_cents >= 0),
    line_total_cents      BIGINT      GENERATED ALWAYS AS (
                                          GREATEST((unit_price_cents * quantity) - line_discount_cents, 0)
                                      ) STORED,
    unit_cogs_cents       BIGINT      NOT NULL DEFAULT 0 CHECK (unit_cogs_cents >= 0),
    configuration         JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_order_items_id_brand UNIQUE (id, brand_id),
    CONSTRAINT fk_order_items_order
        FOREIGN KEY (order_id, brand_id)
        REFERENCES core.orders (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_order_items_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE UNIQUE INDEX idx_order_items_order_external_line
    ON core.order_items (order_id, external_line_item_id)
    WHERE external_line_item_id IS NOT NULL;

CREATE INDEX idx_order_items_brand_order
    ON core.order_items (brand_id, order_id);

CREATE INDEX idx_order_items_brand_variant
    ON core.order_items (brand_id, variant_id)
    WHERE variant_id IS NOT NULL;

CREATE TRIGGER trg_order_items_set_updated_at
    BEFORE UPDATE ON core.order_items
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 6. Order Item Components (3-Model-Number Assemblies & Bundle Consumption Breadcrumb)
CREATE TABLE core.order_item_components (
    id                     UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id               UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    order_item_id          UUID        NOT NULL,
    component_variant_id   UUID        NOT NULL,
    component_sku_snapshot TEXT        NOT NULL,
    model_number_snapshot  TEXT,
    quantity_consumed      INTEGER     NOT NULL CHECK (quantity_consumed > 0),
    currency               CHAR(3)     NOT NULL DEFAULT 'USD',
    unit_cogs_cents        BIGINT      NOT NULL DEFAULT 0 CHECK (unit_cogs_cents >= 0),
    created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_order_item_components_item_component UNIQUE (order_item_id, component_variant_id),
    CONSTRAINT fk_order_item_components_order_item
        FOREIGN KEY (order_item_id, brand_id)
        REFERENCES core.order_items (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_order_item_components_variant
        FOREIGN KEY (component_variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_order_item_components_brand_component
    ON core.order_item_components (brand_id, component_variant_id);

-- 7. Fulfillments (Shipments, Tracking & Actual Postage/3PL Costs)
CREATE TABLE core.fulfillments (
    id                      UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id                UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    order_id                UUID        NOT NULL,
    location_id             UUID,
    external_fulfillment_id TEXT,
    status                  TEXT        NOT NULL DEFAULT 'pending'
                                        CHECK (status IN (
                                            'pending',
                                            'in_transit',
                                            'out_for_delivery',
                                            'delivered',
                                            'attempted_delivery',
                                            'failure',
                                            'cancelled'
                                        )),
    carrier                 TEXT,
    service_level           TEXT,
    tracking_number         TEXT,
    tracking_url            TEXT,
    currency                CHAR(3)     NOT NULL DEFAULT 'USD',
    shipping_cost_cents     BIGINT      NOT NULL DEFAULT 0 CHECK (shipping_cost_cents >= 0),
    shipped_at              TIMESTAMPTZ,
    delivered_at            TIMESTAMPTZ,
    raw_payload             JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT fk_fulfillments_order
        FOREIGN KEY (order_id, brand_id)
        REFERENCES core.orders (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_fulfillments_location
        FOREIGN KEY (location_id, brand_id)
        REFERENCES core.locations (id, brand_id) ON DELETE RESTRICT
);

CREATE UNIQUE INDEX idx_fulfillments_order_external
    ON core.fulfillments (order_id, external_fulfillment_id)
    WHERE external_fulfillment_id IS NOT NULL;

CREATE INDEX idx_fulfillments_brand_order
    ON core.fulfillments (brand_id, order_id);

CREATE INDEX idx_fulfillments_tracking_number
    ON core.fulfillments (brand_id, tracking_number)
    WHERE tracking_number IS NOT NULL;

CREATE TRIGGER trg_fulfillments_set_updated_at
    BEFORE UPDATE ON core.fulfillments
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();
