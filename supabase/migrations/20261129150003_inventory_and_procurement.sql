-- Migration 0003: Inventory Source of Truth, Procurement & Atomic Stock Functions
-- Tables: core.locations, core.inventory_ledger, core.inventory_levels,
--         core.inventory_sync_outbox, core.vendors, core.vendor_skus,
--         core.purchase_orders, core.purchase_order_items, core.po_receipts
-- Functions: core.enqueue_inventory_sync, core.record_inventory_movement, core.receive_po_item

-- 1. Inventory Locations (Physical & Marketplace Stock Pools)
CREATE TABLE core.locations (
    id                   UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id             UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    code                 TEXT        NOT NULL,
    name                 TEXT        NOT NULL,
    location_type        TEXT        NOT NULL
                                     CHECK (location_type IN (
                                         'warehouse',
                                         '3pl',
                                         'marketplace_fba',
                                         'marketplace_fbt',
                                         'retail'
                                     )),
    inventory_authority  TEXT        NOT NULL
                                     CHECK (inventory_authority IN (
                                         'internal_master',
                                         'marketplace_managed'
                                     )),
    external_location_id TEXT,
    country_code         CHAR(2)     NOT NULL DEFAULT 'US',
    region_code          TEXT,
    is_active            BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata             JSONB       NOT NULL DEFAULT '{}'::jsonb,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_locations_brand_code UNIQUE (brand_id, code),
    CONSTRAINT uq_locations_id_brand   UNIQUE (id, brand_id)
);

CREATE INDEX idx_locations_brand_authority
    ON core.locations (brand_id, inventory_authority)
    WHERE is_active = TRUE;

CREATE TRIGGER trg_locations_set_updated_at
    BEFORE UPDATE ON core.locations
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 2. Append-Only Inventory Ledger (Idempotent Audit Log)
CREATE TABLE core.inventory_ledger (
    id              UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id        UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    variant_id      UUID        NOT NULL,
    location_id     UUID        NOT NULL,
    quantity_delta  INTEGER     NOT NULL CHECK (quantity_delta <> 0),
    reason          TEXT        NOT NULL
                                CHECK (reason IN (
                                    'po_receipt',
                                    'sale',
                                    'component_consumption',
                                    'cancellation',
                                    'return',
                                    'transfer_in',
                                    'transfer_out',
                                    'cycle_count',
                                    'adjustment',
                                    'fba_reconciliation'
                                )),
    reference_type  TEXT,
    reference_id    UUID,
    unit_cost_cents BIGINT      CHECK (unit_cost_cents IS NULL OR unit_cost_cents >= 0),
    currency        CHAR(3)     NOT NULL DEFAULT 'USD',
    idempotency_key TEXT        NOT NULL UNIQUE,
    notes           TEXT,
    created_by      TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT fk_inventory_ledger_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_inventory_ledger_location
        FOREIGN KEY (location_id, brand_id)
        REFERENCES core.locations (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_inventory_ledger_brand_variant_loc_created
    ON core.inventory_ledger (brand_id, variant_id, location_id, created_at DESC);

CREATE INDEX idx_inventory_ledger_reference
    ON core.inventory_ledger (reference_type, reference_id)
    WHERE reference_id IS NOT NULL;

CREATE INDEX idx_inventory_ledger_reason_created
    ON core.inventory_ledger (brand_id, reason, created_at DESC);

-- Guardrail: enforce append-only immutability on core.inventory_ledger
CREATE OR REPLACE FUNCTION core.prevent_inventory_ledger_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'core.inventory_ledger is append-only; write a compensating ledger movement instead.';
END;
$$;

CREATE TRIGGER trg_inventory_ledger_append_only
    BEFORE UPDATE OR DELETE ON core.inventory_ledger
    FOR EACH ROW EXECUTE FUNCTION core.prevent_inventory_ledger_mutation();

-- 3. Inventory Levels (Fast Materialized Stock State)
CREATE TABLE core.inventory_levels (
    variant_id     UUID        NOT NULL,
    location_id    UUID        NOT NULL,
    brand_id       UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    on_hand        INTEGER     NOT NULL DEFAULT 0,
    reserved       INTEGER     NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    incoming       INTEGER     NOT NULL DEFAULT 0 CHECK (incoming >= 0),
    safety_stock   INTEGER     NOT NULL DEFAULT 0 CHECK (safety_stock >= 0),
    available      INTEGER     GENERATED ALWAYS AS (
                                   GREATEST(on_hand - reserved - safety_stock, 0)
                               ) STORED,
    last_ledger_id UUID        REFERENCES core.inventory_ledger(id) ON DELETE SET NULL,
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (variant_id, location_id),
    CONSTRAINT fk_inventory_levels_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_inventory_levels_location
        FOREIGN KEY (location_id, brand_id)
        REFERENCES core.locations (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_inventory_levels_brand_location
    ON core.inventory_levels (brand_id, location_id);

CREATE TRIGGER trg_inventory_levels_set_updated_at
    BEFORE UPDATE ON core.inventory_levels
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 4. Inventory Sync Outbox (Decoupled Outbound Channel Push Queue)
CREATE TABLE core.inventory_sync_outbox (
    id               UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id         UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    channel_id       UUID        NOT NULL,
    variant_id       UUID        NOT NULL,
    location_id      UUID        NOT NULL,
    target_quantity  INTEGER     NOT NULL CHECK (target_quantity >= 0),
    status           TEXT        NOT NULL DEFAULT 'pending'
                                 CHECK (status IN (
                                     'pending',
                                     'processing',
                                     'succeeded',
                                     'failed',
                                     'superseded'
                                 )),
    attempts         INTEGER     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_attempt_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_error       TEXT,
    source_ledger_id UUID        REFERENCES core.inventory_ledger(id) ON DELETE SET NULL,
    processed_at     TIMESTAMPTZ,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT fk_inventory_sync_outbox_channel
        FOREIGN KEY (channel_id, brand_id)
        REFERENCES core.sales_channels (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_inventory_sync_outbox_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_inventory_sync_outbox_location
        FOREIGN KEY (location_id, brand_id)
        REFERENCES core.locations (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_inventory_sync_outbox_pending
    ON core.inventory_sync_outbox (next_attempt_at, created_at)
    WHERE status IN ('pending', 'failed');

CREATE INDEX idx_inventory_sync_outbox_brand_channel_variant
    ON core.inventory_sync_outbox (brand_id, channel_id, variant_id, status);

CREATE TRIGGER trg_inventory_sync_outbox_set_updated_at
    BEFORE UPDATE ON core.inventory_sync_outbox
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 5. Vendors (Suppliers)
CREATE TABLE core.vendors (
    id                     UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id               UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    code                   TEXT        NOT NULL,
    name                   TEXT        NOT NULL,
    contact_name           TEXT,
    contact_email          TEXT,
    payment_terms          TEXT,
    default_lead_time_days INTEGER     NOT NULL DEFAULT 30 CHECK (default_lead_time_days >= 0),
    currency               CHAR(3)     NOT NULL DEFAULT 'USD',
    is_active              BOOLEAN     NOT NULL DEFAULT TRUE,
    notes                  TEXT,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_vendors_brand_code UNIQUE (brand_id, code),
    CONSTRAINT uq_vendors_id_brand   UNIQUE (id, brand_id)
);

CREATE TRIGGER trg_vendors_set_updated_at
    BEFORE UPDATE ON core.vendors
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 6. Vendor SKUs (Supplier Pricing, MOQ & Lead Times)
CREATE TABLE core.vendor_skus (
    id              UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id        UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    vendor_id       UUID        NOT NULL,
    variant_id      UUID        NOT NULL,
    vendor_sku      TEXT        NOT NULL,
    currency        CHAR(3)     NOT NULL DEFAULT 'USD',
    unit_cost_cents BIGINT      NOT NULL CHECK (unit_cost_cents >= 0),
    moq             INTEGER     NOT NULL DEFAULT 1 CHECK (moq > 0),
    case_pack_qty   INTEGER     NOT NULL DEFAULT 1 CHECK (case_pack_qty > 0),
    lead_time_days  INTEGER     CHECK (lead_time_days IS NULL OR lead_time_days >= 0),
    is_preferred    BOOLEAN     NOT NULL DEFAULT FALSE,
    notes           TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_vendor_skus_vendor_variant UNIQUE (vendor_id, variant_id),
    CONSTRAINT fk_vendor_skus_vendor
        FOREIGN KEY (vendor_id, brand_id)
        REFERENCES core.vendors (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_vendor_skus_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE UNIQUE INDEX idx_vendor_skus_one_preferred_per_variant
    ON core.vendor_skus (variant_id)
    WHERE is_preferred = TRUE;

CREATE INDEX idx_vendor_skus_brand_variant
    ON core.vendor_skus (brand_id, variant_id);

CREATE TRIGGER trg_vendor_skus_set_updated_at
    BEFORE UPDATE ON core.vendor_skus
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 7. Purchase Orders
CREATE TABLE core.purchase_orders (
    id                      UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id                UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    po_number               TEXT        NOT NULL,
    vendor_id               UUID        NOT NULL,
    destination_location_id UUID        NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'draft'
                                        CHECK (status IN (
                                            'draft',
                                            'submitted',
                                            'in_transit',
                                            'partially_received',
                                            'received',
                                            'cancelled'
                                        )),
    currency                CHAR(3)     NOT NULL DEFAULT 'USD',
    ordered_at              TIMESTAMPTZ,
    expected_at             TIMESTAMPTZ,
    received_at             TIMESTAMPTZ,
    subtotal_cents          BIGINT      NOT NULL DEFAULT 0 CHECK (subtotal_cents >= 0),
    freight_cents           BIGINT      NOT NULL DEFAULT 0 CHECK (freight_cents >= 0),
    duties_tariffs_cents    BIGINT      NOT NULL DEFAULT 0 CHECK (duties_tariffs_cents >= 0),
    other_fees_cents        BIGINT      NOT NULL DEFAULT 0 CHECK (other_fees_cents >= 0),
    total_cents             BIGINT      GENERATED ALWAYS AS (
                                            subtotal_cents + freight_cents + duties_tariffs_cents + other_fees_cents
                                        ) STORED,
    notes                   TEXT,
    created_by              TEXT,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_purchase_orders_brand_number UNIQUE (brand_id, po_number),
    CONSTRAINT uq_purchase_orders_id_brand     UNIQUE (id, brand_id),
    CONSTRAINT fk_purchase_orders_vendor
        FOREIGN KEY (vendor_id, brand_id)
        REFERENCES core.vendors (id, brand_id) ON DELETE RESTRICT,
    CONSTRAINT fk_purchase_orders_destination_location
        FOREIGN KEY (destination_location_id, brand_id)
        REFERENCES core.locations (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_purchase_orders_brand_status
    ON core.purchase_orders (brand_id, status, expected_at);

CREATE TRIGGER trg_purchase_orders_set_updated_at
    BEFORE UPDATE ON core.purchase_orders
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 8. Purchase Order Items
-- allocated_landed_cost_cents stores per-unit allocated freight/duties/fees overhead;
-- landed_unit_cost_cents = unit_cost_cents + allocated_landed_cost_cents.
CREATE TABLE core.purchase_order_items (
    id                          UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id                    UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    purchase_order_id           UUID        NOT NULL,
    variant_id                  UUID        NOT NULL,
    vendor_sku_snapshot         TEXT,
    qty_ordered                 INTEGER     NOT NULL CHECK (qty_ordered > 0),
    qty_received                INTEGER     NOT NULL DEFAULT 0
                                            CHECK (qty_received >= 0 AND qty_received <= qty_ordered),
    currency                    CHAR(3)     NOT NULL DEFAULT 'USD',
    unit_cost_cents             BIGINT      NOT NULL CHECK (unit_cost_cents >= 0),
    allocated_landed_cost_cents BIGINT      NOT NULL DEFAULT 0
                                            CHECK (allocated_landed_cost_cents >= 0),
    landed_unit_cost_cents      BIGINT      GENERATED ALWAYS AS (
                                                unit_cost_cents + allocated_landed_cost_cents
                                            ) STORED,
    created_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_purchase_order_items_po_variant UNIQUE (purchase_order_id, variant_id),
    CONSTRAINT uq_purchase_order_items_id_brand   UNIQUE (id, brand_id),
    CONSTRAINT fk_purchase_order_items_po
        FOREIGN KEY (purchase_order_id, brand_id)
        REFERENCES core.purchase_orders (id, brand_id) ON DELETE CASCADE,
    CONSTRAINT fk_purchase_order_items_variant
        FOREIGN KEY (variant_id, brand_id)
        REFERENCES core.product_variants (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_purchase_order_items_brand_variant
    ON core.purchase_order_items (brand_id, variant_id);

CREATE TRIGGER trg_purchase_order_items_set_updated_at
    BEFORE UPDATE ON core.purchase_order_items
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 9. PO Receipts (Partial or Full Receiving Events)
CREATE TABLE core.po_receipts (
    id                     UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id               UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    po_item_id             UUID        NOT NULL,
    qty_received           INTEGER     NOT NULL CHECK (qty_received > 0),
    unit_landed_cost_cents BIGINT      NOT NULL CHECK (unit_landed_cost_cents >= 0),
    currency               CHAR(3)     NOT NULL DEFAULT 'USD',
    ledger_id              UUID        REFERENCES core.inventory_ledger(id) ON DELETE RESTRICT,
    idempotency_key        TEXT        NOT NULL UNIQUE,
    received_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    received_by            TEXT,
    notes                  TEXT,
    created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT fk_po_receipts_po_item
        FOREIGN KEY (po_item_id, brand_id)
        REFERENCES core.purchase_order_items (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_po_receipts_brand_po_item
    ON core.po_receipts (brand_id, po_item_id, received_at DESC);

-- =============================================================================
-- Trigger: Keep inventory_levels.incoming synchronized on PO submit / cancel
-- =============================================================================
CREATE OR REPLACE FUNCTION core.sync_po_incoming_inventory()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
BEGIN
    -- Draft -> Submitted/In-Transit: add open quantities to incoming
    IF OLD.status = 'draft' AND NEW.status IN ('submitted', 'in_transit') THEN
        FOR v_item IN
            SELECT variant_id, (qty_ordered - qty_received) AS open_qty
            FROM core.purchase_order_items
            WHERE purchase_order_id = NEW.id
              AND qty_ordered > qty_received
        LOOP
            INSERT INTO core.inventory_levels (
                variant_id, location_id, brand_id, incoming, updated_at
            )
            VALUES (
                v_item.variant_id, NEW.destination_location_id, NEW.brand_id, v_item.open_qty, NOW()
            )
            ON CONFLICT (variant_id, location_id) DO UPDATE
            SET incoming   = core.inventory_levels.incoming + EXCLUDED.incoming,
                updated_at = NOW();
        END LOOP;

    -- Open PO -> Cancelled: remove remaining unreceived quantities from incoming
    ELSIF OLD.status IN ('submitted', 'in_transit', 'partially_received')
      AND NEW.status = 'cancelled' THEN
        FOR v_item IN
            SELECT variant_id, (qty_ordered - qty_received) AS open_qty
            FROM core.purchase_order_items
            WHERE purchase_order_id = NEW.id
              AND qty_ordered > qty_received
        LOOP
            UPDATE core.inventory_levels
            SET incoming   = GREATEST(incoming - v_item.open_qty, 0),
                updated_at = NOW()
            WHERE variant_id  = v_item.variant_id
              AND location_id = NEW.destination_location_id
              AND brand_id    = NEW.brand_id;
        END LOOP;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_purchase_orders_sync_incoming
    AFTER UPDATE OF status ON core.purchase_orders
    FOR EACH ROW EXECUTE FUNCTION core.sync_po_incoming_inventory();

-- =============================================================================
-- Atomic Function: Enqueue outbound channel sync rows for internal_master stock
-- =============================================================================
CREATE OR REPLACE FUNCTION core.enqueue_inventory_sync(
    p_brand_id           UUID,
    p_variant_id         UUID,
    p_location_id        UUID,
    p_source_ledger_id   UUID DEFAULT NULL,
    p_exclude_channel_id UUID DEFAULT NULL
)
RETURNS INTEGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_authority      TEXT;
    v_base_available INTEGER;
    v_listing        RECORD;
    v_target_qty     INTEGER;
    v_enqueued_count INTEGER := 0;
BEGIN
    SELECT inventory_authority
    INTO v_authority
    FROM core.locations
    WHERE id = p_location_id
      AND brand_id = p_brand_id;

    -- Never push outbound stock updates from marketplace_managed locations (e.g., Amazon FBA)
    IF v_authority IS DISTINCT FROM 'internal_master' THEN
        RETURN 0;
    END IF;

    -- Aggregate available stock across all active internal_master locations for this brand + variant
    SELECT COALESCE(SUM(il.available), 0)::INTEGER
    INTO v_base_available
    FROM core.inventory_levels il
    JOIN core.locations l
      ON l.id = il.location_id
     AND l.brand_id = il.brand_id
    WHERE il.brand_id = p_brand_id
      AND il.variant_id = p_variant_id
      AND l.is_active = TRUE
      AND l.inventory_authority = 'internal_master';

    FOR v_listing IN
        SELECT cl.channel_id, cl.safety_stock_override
        FROM core.channel_listings cl
        JOIN core.sales_channels sc
          ON sc.id = cl.channel_id
         AND sc.brand_id = cl.brand_id
        WHERE cl.brand_id = p_brand_id
          AND cl.variant_id = p_variant_id
          AND cl.status = 'active'
          AND cl.sync_inventory = TRUE
          AND COALESCE(cl.fulfillment_channel, '') <> 'FBA'
          AND sc.is_active = TRUE
          AND (p_exclude_channel_id IS NULL OR cl.channel_id <> p_exclude_channel_id)
    LOOP
        v_target_qty := GREATEST(v_base_available - COALESCE(v_listing.safety_stock_override, 0), 0);

        -- Supersede stale pending outbox messages for the same channel + variant + location
        UPDATE core.inventory_sync_outbox
        SET status     = 'superseded',
            updated_at = NOW()
        WHERE brand_id    = p_brand_id
          AND channel_id  = v_listing.channel_id
          AND variant_id  = p_variant_id
          AND location_id = p_location_id
          AND status      = 'pending';

        INSERT INTO core.inventory_sync_outbox (
            brand_id,
            channel_id,
            variant_id,
            location_id,
            target_quantity,
            status,
            source_ledger_id
        )
        VALUES (
            p_brand_id,
            v_listing.channel_id,
            p_variant_id,
            p_location_id,
            v_target_qty,
            'pending',
            p_source_ledger_id
        );

        v_enqueued_count := v_enqueued_count + 1;
    END LOOP;

    RETURN v_enqueued_count;
END;
$$;

-- =============================================================================
-- Atomic Function: core.record_inventory_movement(...)
-- Writes an idempotent ledger entry, updates inventory_levels, recalculates
-- weighted-average current_cogs_cents on PO receipts, and enqueues outbox syncs.
-- =============================================================================
CREATE OR REPLACE FUNCTION core.record_inventory_movement(
    p_brand_id           UUID,
    p_variant_id         UUID,
    p_location_id        UUID,
    p_quantity_delta     INTEGER,
    p_reason             TEXT,
    p_idempotency_key    TEXT,
    p_reference_type     TEXT    DEFAULT NULL,
    p_reference_id       UUID    DEFAULT NULL,
    p_unit_cost_cents    BIGINT  DEFAULT NULL,
    p_currency           CHAR(3) DEFAULT 'USD',
    p_notes              TEXT    DEFAULT NULL,
    p_created_by         TEXT    DEFAULT NULL,
    p_exclude_channel_id UUID    DEFAULT NULL
)
RETURNS TABLE (
    ledger_id       UUID,
    applied         BOOLEAN,
    new_on_hand     INTEGER,
    new_available   INTEGER,
    new_cogs_cents  BIGINT,
    outbox_enqueued INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_ledger_id       UUID;
    v_old_cogs_cents  BIGINT;
    v_new_cogs_cents  BIGINT;
    v_prior_on_hand   INTEGER;
    v_new_on_hand     INTEGER;
    v_new_available   INTEGER;
    v_outbox_enqueued INTEGER := 0;
BEGIN
    IF p_quantity_delta IS NULL OR p_quantity_delta = 0 THEN
        RAISE EXCEPTION 'p_quantity_delta must be non-zero';
    END IF;

    IF p_idempotency_key IS NULL OR BTRIM(p_idempotency_key) = '' THEN
        RAISE EXCEPTION 'p_idempotency_key is required';
    END IF;

    -- 1. Idempotent ledger insert (Rule 6: duplicate retries fail safely without double-mutation)
    INSERT INTO core.inventory_ledger (
        brand_id,
        variant_id,
        location_id,
        quantity_delta,
        reason,
        reference_type,
        reference_id,
        unit_cost_cents,
        currency,
        idempotency_key,
        notes,
        created_by
    )
    VALUES (
        p_brand_id,
        p_variant_id,
        p_location_id,
        p_quantity_delta,
        p_reason,
        p_reference_type,
        p_reference_id,
        p_unit_cost_cents,
        p_currency,
        p_idempotency_key,
        p_notes,
        p_created_by
    )
    ON CONFLICT (idempotency_key) DO NOTHING
    RETURNING id INTO v_ledger_id;

    -- Duplicate idempotency_key: return existing state with applied = FALSE
    IF v_ledger_id IS NULL THEN
        SELECT id INTO v_ledger_id
        FROM core.inventory_ledger
        WHERE idempotency_key = p_idempotency_key;

        SELECT COALESCE(il.on_hand, 0), COALESCE(il.available, 0)
        INTO v_new_on_hand, v_new_available
        FROM core.inventory_levels il
        WHERE il.variant_id = p_variant_id
          AND il.location_id = p_location_id;

        SELECT pv.current_cogs_cents
        INTO v_new_cogs_cents
        FROM core.product_variants pv
        WHERE pv.id = p_variant_id
          AND pv.brand_id = p_brand_id;

        RETURN QUERY SELECT
            v_ledger_id,
            FALSE,
            COALESCE(v_new_on_hand, 0),
            COALESCE(v_new_available, 0),
            COALESCE(v_new_cogs_cents, 0::BIGINT),
            0;
        RETURN;
    END IF;

    -- 2. Lock variant and recalculate weighted-average COGS on positive PO receipts
    SELECT pv.current_cogs_cents
    INTO v_old_cogs_cents
    FROM core.product_variants pv
    WHERE pv.id = p_variant_id
      AND pv.brand_id = p_brand_id
    FOR UPDATE;

    v_new_cogs_cents := v_old_cogs_cents;

    IF p_reason = 'po_receipt' AND p_quantity_delta > 0 AND p_unit_cost_cents IS NOT NULL THEN
        SELECT GREATEST(COALESCE(SUM(il.on_hand), 0), 0)::INTEGER
        INTO v_prior_on_hand
        FROM core.inventory_levels il
        WHERE il.brand_id = p_brand_id
          AND il.variant_id = p_variant_id;

        IF v_prior_on_hand <= 0 THEN
            v_new_cogs_cents := p_unit_cost_cents;
        ELSE
            v_new_cogs_cents := ROUND(
                (
                    v_prior_on_hand::NUMERIC * v_old_cogs_cents::NUMERIC
                    + p_quantity_delta::NUMERIC * p_unit_cost_cents::NUMERIC
                ) / (v_prior_on_hand + p_quantity_delta)::NUMERIC
            )::BIGINT;
        END IF;

        UPDATE core.product_variants
        SET current_cogs_cents = v_new_cogs_cents,
            updated_at         = NOW()
        WHERE id       = p_variant_id
          AND brand_id = p_brand_id;
    END IF;

    -- 3. Atomically upsert materialized inventory_levels
    INSERT INTO core.inventory_levels (
        variant_id,
        location_id,
        brand_id,
        on_hand,
        last_ledger_id,
        updated_at
    )
    VALUES (
        p_variant_id,
        p_location_id,
        p_brand_id,
        p_quantity_delta,
        v_ledger_id,
        NOW()
    )
    ON CONFLICT (variant_id, location_id) DO UPDATE
    SET on_hand        = core.inventory_levels.on_hand + EXCLUDED.on_hand,
        last_ledger_id = EXCLUDED.last_ledger_id,
        updated_at     = NOW()
    RETURNING on_hand, available
    INTO v_new_on_hand, v_new_available;

    -- 4. Enqueue outbound sync messages if location is internal_master
    v_outbox_enqueued := core.enqueue_inventory_sync(
        p_brand_id           => p_brand_id,
        p_variant_id         => p_variant_id,
        p_location_id        => p_location_id,
        p_source_ledger_id   => v_ledger_id,
        p_exclude_channel_id => p_exclude_channel_id
    );

    RETURN QUERY SELECT
        v_ledger_id,
        TRUE,
        v_new_on_hand,
        v_new_available,
        v_new_cogs_cents,
        v_outbox_enqueued;
END;
$$;

-- =============================================================================
-- Atomic Function: core.receive_po_item(...)
-- Validates quantities, records a po_receipt, decrements incoming, writes
-- 'po_receipt' to inventory_ledger, updates on_hand & weighted-average COGS,
-- updates PO status, and enqueues outbound inventory_sync_outbox rows.
-- =============================================================================
CREATE OR REPLACE FUNCTION core.receive_po_item(
    p_po_item_id      UUID,
    p_qty_received    INTEGER,
    p_idempotency_key TEXT,
    p_received_by     TEXT        DEFAULT NULL,
    p_notes           TEXT        DEFAULT NULL,
    p_received_at     TIMESTAMPTZ DEFAULT NOW()
)
RETURNS TABLE (
    po_receipt_id   UUID,
    ledger_id       UUID,
    applied         BOOLEAN,
    new_on_hand     INTEGER,
    new_incoming    INTEGER,
    new_cogs_cents  BIGINT,
    po_status       TEXT,
    outbox_enqueued INTEGER
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_existing_receipt core.po_receipts%ROWTYPE;
    v_poi              core.purchase_order_items%ROWTYPE;
    v_po               core.purchase_orders%ROWTYPE;
    v_unit_landed_cost BIGINT;
    v_move             RECORD;
    v_receipt_id       UUID;
    v_new_incoming     INTEGER;
    v_po_status        TEXT;
    v_has_open_items   BOOLEAN;
BEGIN
    IF p_qty_received IS NULL OR p_qty_received <= 0 THEN
        RAISE EXCEPTION 'p_qty_received must be greater than 0';
    END IF;

    IF p_idempotency_key IS NULL OR BTRIM(p_idempotency_key) = '' THEN
        RAISE EXCEPTION 'p_idempotency_key is required';
    END IF;

    -- Fast idempotent exit if this receiving event was already processed
    SELECT *
    INTO v_existing_receipt
    FROM core.po_receipts
    WHERE idempotency_key = p_idempotency_key;

    IF FOUND THEN
        SELECT poi.* INTO v_poi
        FROM core.purchase_order_items poi
        WHERE poi.id = v_existing_receipt.po_item_id;

        SELECT po.* INTO v_po
        FROM core.purchase_orders po
        WHERE po.id = v_poi.purchase_order_id;

        RETURN QUERY
        SELECT
            v_existing_receipt.id,
            v_existing_receipt.ledger_id,
            FALSE,
            COALESCE(il.on_hand, 0),
            COALESCE(il.incoming, 0),
            COALESCE(pv.current_cogs_cents, 0::BIGINT),
            v_po.status,
            0
        FROM core.product_variants pv
        LEFT JOIN core.inventory_levels il
          ON il.variant_id = v_poi.variant_id
         AND il.location_id = v_po.destination_location_id
        WHERE pv.id = v_poi.variant_id;
        RETURN;
    END IF;

    -- Lock PO item and parent PO to prevent concurrent over-receiving
    SELECT *
    INTO v_poi
    FROM core.purchase_order_items
    WHERE id = p_po_item_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Purchase order item % not found', p_po_item_id;
    END IF;

    SELECT *
    INTO v_po
    FROM core.purchase_orders
    WHERE id = v_poi.purchase_order_id
    FOR UPDATE;

    IF v_po.status NOT IN ('submitted', 'in_transit', 'partially_received') THEN
        RAISE EXCEPTION 'Cannot receive items for PO % in status "%"', v_po.po_number, v_po.status;
    END IF;

    IF (v_poi.qty_received + p_qty_received) > v_poi.qty_ordered THEN
        RAISE EXCEPTION
            'Receiving % units for PO % exceeds remaining open quantity (% ordered, % already received)',
            p_qty_received, v_po.po_number, v_poi.qty_ordered, v_poi.qty_received;
    END IF;

    v_unit_landed_cost := v_poi.unit_cost_cents + v_poi.allocated_landed_cost_cents;

    -- Write ledger entry, recalculate weighted-average COGS, increment on_hand, enqueue outbox
    SELECT *
    INTO v_move
    FROM core.record_inventory_movement(
        p_brand_id        => v_po.brand_id,
        p_variant_id      => v_poi.variant_id,
        p_location_id     => v_po.destination_location_id,
        p_quantity_delta  => p_qty_received,
        p_reason          => 'po_receipt',
        p_idempotency_key => 'po_receipt:' || p_idempotency_key,
        p_reference_type  => 'purchase_order_item',
        p_reference_id    => v_poi.id,
        p_unit_cost_cents => v_unit_landed_cost,
        p_currency        => v_poi.currency,
        p_notes           => p_notes,
        p_created_by      => p_received_by
    );

    -- Log PO receipt event
    INSERT INTO core.po_receipts (
        brand_id,
        po_item_id,
        qty_received,
        unit_landed_cost_cents,
        currency,
        ledger_id,
        idempotency_key,
        received_at,
        received_by,
        notes
    )
    VALUES (
        v_po.brand_id,
        v_poi.id,
        p_qty_received,
        v_unit_landed_cost,
        v_poi.currency,
        v_move.ledger_id,
        p_idempotency_key,
        p_received_at,
        p_received_by,
        p_notes
    )
    RETURNING id INTO v_receipt_id;

    -- Increment PO item received count
    UPDATE core.purchase_order_items
    SET qty_received = qty_received + p_qty_received,
        updated_at   = NOW()
    WHERE id = v_poi.id;

    -- Decrement incoming stock on destination location
    UPDATE core.inventory_levels
    SET incoming   = GREATEST(incoming - p_qty_received, 0),
        updated_at = NOW()
    WHERE variant_id  = v_poi.variant_id
      AND location_id = v_po.destination_location_id
      AND brand_id    = v_po.brand_id
    RETURNING incoming INTO v_new_incoming;

    -- Advance PO header status to partially_received or received
    SELECT EXISTS (
        SELECT 1
        FROM core.purchase_order_items
        WHERE purchase_order_id = v_po.id
          AND qty_received < qty_ordered
    )
    INTO v_has_open_items;

    IF v_has_open_items THEN
        v_po_status := 'partially_received';
        UPDATE core.purchase_orders
        SET status     = v_po_status,
            updated_at = NOW()
        WHERE id = v_po.id;
    ELSE
        v_po_status := 'received';
        UPDATE core.purchase_orders
        SET status      = v_po_status,
            received_at = p_received_at,
            updated_at  = NOW()
        WHERE id = v_po.id;
    END IF;

    RETURN QUERY SELECT
        v_receipt_id,
        v_move.ledger_id,
        TRUE,
        v_move.new_on_hand,
        COALESCE(v_new_incoming, 0),
        v_move.new_cogs_cents,
        v_po_status,
        v_move.outbox_enqueued;
END;
$$;
