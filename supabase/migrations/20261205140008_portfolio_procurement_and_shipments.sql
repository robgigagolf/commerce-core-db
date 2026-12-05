-- Migration 0008: Portfolio-Shared Procurement, Cross-Brand Selling, Partial Shipments,
--                 Payments & Landed Costs
--
-- Enables:
--   1. Multi-brand container POs, shared warehouses (MAIN-WH), and shared suppliers (brand_id IS NULL).
--   2. Cross-brand selling & inventory sync across portfolio brands (mitfit, gigagolf, pursuit,
--      ashley-elaine): any portfolio SKU can be listed on any brand's storefront, bundled across
--      brands, sold on a single storefront order, fulfilled from MAIN-WH, and synced outbound to
--      every active channel where it is listed.
--   3. Modern partial-shipment tracking (core.po_shipments), vendor payment/deposit tracking
--      (core.po_payments), and third-party freight/duties/brokerage bills (core.po_landed_costs).

-- =============================================================================
-- 1. Relax brand_id to nullable (portfolio-shared) on vendors, locations, and
--    purchase_orders, and replace cross-brand-blocking composite FKs cleanly.
-- =============================================================================

-- 1a. Drop composite FKs referencing core.locations (id, brand_id)
ALTER TABLE core.inventory_ledger
    DROP CONSTRAINT fk_inventory_ledger_location;

ALTER TABLE core.inventory_levels
    DROP CONSTRAINT fk_inventory_levels_location;

ALTER TABLE core.inventory_sync_outbox
    DROP CONSTRAINT fk_inventory_sync_outbox_location;

ALTER TABLE core.purchase_orders
    DROP CONSTRAINT fk_purchase_orders_destination_location;

ALTER TABLE core.fulfillments
    DROP CONSTRAINT fk_fulfillments_location;

-- 1b. Drop composite FKs referencing core.vendors (id, brand_id)
ALTER TABLE core.vendor_skus
    DROP CONSTRAINT fk_vendor_skus_vendor;

ALTER TABLE core.purchase_orders
    DROP CONSTRAINT fk_purchase_orders_vendor;

-- 1c. Drop composite FK referencing core.purchase_orders (id, brand_id)
ALTER TABLE core.purchase_order_items
    DROP CONSTRAINT fk_purchase_order_items_po;

-- 1d. Drop cross-brand-blocking composite FKs on catalog BOMs, channel listings,
--     inventory outbox, order items, and order item components
ALTER TABLE core.bom_components
    DROP CONSTRAINT fk_bom_parent_variant,
    DROP CONSTRAINT fk_bom_component_variant;

ALTER TABLE core.channel_listings
    DROP CONSTRAINT fk_channel_listings_channel,
    DROP CONSTRAINT fk_channel_listings_variant;

ALTER TABLE core.inventory_sync_outbox
    DROP CONSTRAINT fk_inventory_sync_outbox_channel,
    DROP CONSTRAINT fk_inventory_sync_outbox_variant;

ALTER TABLE core.order_items
    DROP CONSTRAINT fk_order_items_order,
    DROP CONSTRAINT fk_order_items_variant;

ALTER TABLE core.order_item_components
    DROP CONSTRAINT fk_order_item_components_order_item,
    DROP CONSTRAINT fk_order_item_components_variant;

-- 1e. Allow NULL brand_id (portfolio-shared) on vendors, locations, purchase_orders
ALTER TABLE core.vendors
    ALTER COLUMN brand_id DROP NOT NULL;

ALTER TABLE core.locations
    ALTER COLUMN brand_id DROP NOT NULL;

ALTER TABLE core.purchase_orders
    ALTER COLUMN brand_id DROP NOT NULL;

-- 1f. Ensure core.purchase_order_items.brand_id is present, backfilled from product_variants, and NOT NULL
ALTER TABLE core.purchase_order_items
    ADD COLUMN IF NOT EXISTS brand_id UUID REFERENCES core.brands(id) ON DELETE RESTRICT;

UPDATE core.purchase_order_items poi
SET brand_id = pv.brand_id
FROM core.product_variants pv
WHERE pv.id = poi.variant_id
  AND poi.brand_id IS NULL;

ALTER TABLE core.purchase_order_items
    ALTER COLUMN brand_id SET NOT NULL;

-- 1g. Recreate clean single-column UUID FKs supporting portfolio-shared parents & cross-brand selling
ALTER TABLE core.inventory_ledger
    ADD CONSTRAINT fk_inventory_ledger_location
    FOREIGN KEY (location_id) REFERENCES core.locations (id) ON DELETE RESTRICT;

ALTER TABLE core.inventory_levels
    ADD CONSTRAINT fk_inventory_levels_location
    FOREIGN KEY (location_id) REFERENCES core.locations (id) ON DELETE RESTRICT;

ALTER TABLE core.inventory_sync_outbox
    ADD CONSTRAINT fk_inventory_sync_outbox_location
    FOREIGN KEY (location_id) REFERENCES core.locations (id) ON DELETE RESTRICT,
    ADD CONSTRAINT fk_inventory_sync_outbox_channel
    FOREIGN KEY (channel_id) REFERENCES core.sales_channels (id) ON DELETE RESTRICT,
    ADD CONSTRAINT fk_inventory_sync_outbox_variant
    FOREIGN KEY (variant_id) REFERENCES core.product_variants (id) ON DELETE RESTRICT;

ALTER TABLE core.fulfillments
    ADD CONSTRAINT fk_fulfillments_location
    FOREIGN KEY (location_id) REFERENCES core.locations (id) ON DELETE RESTRICT;

ALTER TABLE core.vendor_skus
    ADD CONSTRAINT fk_vendor_skus_vendor
    FOREIGN KEY (vendor_id) REFERENCES core.vendors (id) ON DELETE RESTRICT;

ALTER TABLE core.purchase_orders
    ADD CONSTRAINT fk_purchase_orders_vendor
    FOREIGN KEY (vendor_id) REFERENCES core.vendors (id) ON DELETE RESTRICT,
    ADD CONSTRAINT fk_purchase_orders_destination_location
    FOREIGN KEY (destination_location_id) REFERENCES core.locations (id) ON DELETE RESTRICT;

ALTER TABLE core.purchase_order_items
    ADD CONSTRAINT fk_purchase_order_items_po
    FOREIGN KEY (purchase_order_id) REFERENCES core.purchase_orders (id) ON DELETE CASCADE;

ALTER TABLE core.bom_components
    ADD CONSTRAINT fk_bom_parent_variant
    FOREIGN KEY (parent_variant_id) REFERENCES core.product_variants (id) ON DELETE CASCADE,
    ADD CONSTRAINT fk_bom_component_variant
    FOREIGN KEY (component_variant_id) REFERENCES core.product_variants (id) ON DELETE RESTRICT;

ALTER TABLE core.channel_listings
    ADD CONSTRAINT fk_channel_listings_channel
    FOREIGN KEY (channel_id) REFERENCES core.sales_channels (id) ON DELETE RESTRICT,
    ADD CONSTRAINT fk_channel_listings_variant
    FOREIGN KEY (variant_id) REFERENCES core.product_variants (id) ON DELETE RESTRICT;

ALTER TABLE core.order_items
    ADD CONSTRAINT fk_order_items_order
    FOREIGN KEY (order_id) REFERENCES core.orders (id) ON DELETE CASCADE,
    ADD CONSTRAINT fk_order_items_variant
    FOREIGN KEY (variant_id) REFERENCES core.product_variants (id) ON DELETE RESTRICT;

ALTER TABLE core.order_item_components
    ADD CONSTRAINT fk_order_item_components_order_item
    FOREIGN KEY (order_item_id) REFERENCES core.order_items (id) ON DELETE CASCADE,
    ADD CONSTRAINT fk_order_item_components_variant
    FOREIGN KEY (component_variant_id) REFERENCES core.product_variants (id) ON DELETE RESTRICT;

-- Document cross-brand brand_id semantics explicitly on key tables
COMMENT ON COLUMN core.channel_listings.brand_id IS
    'Sales channel (storefront) brand_id; variant_id may belong to any portfolio brand for cross-brand selling.';

COMMENT ON COLUMN core.inventory_sync_outbox.brand_id IS
    'Target sales channel (storefront) brand_id receiving the outbound stock update.';

COMMENT ON COLUMN core.orders.brand_id IS
    'Storefront brand_id where the order was placed (used for storefront P&L and unit economics).';

COMMENT ON COLUMN core.order_items.brand_id IS
    'Product/SKU owner brand_id (may differ from core.orders.brand_id on cross-brand storefront sales).';

COMMENT ON COLUMN core.order_item_components.brand_id IS
    'Consumed component SKU owner brand_id (supports cross-brand kits and assemblies).';

-- 1h. Portfolio-level uniqueness for shared rows (brand_id IS NULL)
--     Existing per-brand unique constraints remain intact for brand-scoped rows.
CREATE UNIQUE INDEX idx_vendors_shared_code
    ON core.vendors (code)
    WHERE brand_id IS NULL;

CREATE UNIQUE INDEX idx_locations_shared_code
    ON core.locations (code)
    WHERE brand_id IS NULL;

CREATE UNIQUE INDEX idx_purchase_orders_shared_po_number
    ON core.purchase_orders (po_number)
    WHERE brand_id IS NULL;

-- 1i. Promote existing live MitFit shared records (MAIN-WH & vendor 130) to
--     portfolio-shared (brand_id = NULL) in place so live on_hand stock and
--     new multi-brand incoming PO stock share the same UUIDs without duplicates.
UPDATE core.locations
SET brand_id   = NULL,
    updated_at = NOW()
WHERE id = (
    SELECT id
    FROM core.locations
    WHERE code = 'MAIN-WH'
      AND brand_id IS NOT NULL
    ORDER BY created_at ASC
    LIMIT 1
)
  AND NOT EXISTS (
      SELECT 1
      FROM core.locations
      WHERE code = 'MAIN-WH'
        AND brand_id IS NULL
  );

UPDATE core.vendors
SET brand_id   = NULL,
    updated_at = NOW()
WHERE id = (
    SELECT id
    FROM core.vendors
    WHERE code = '130'
      AND brand_id IS NOT NULL
    ORDER BY created_at ASC
    LIMIT 1
)
  AND NOT EXISTS (
      SELECT 1
      FROM core.vendors
      WHERE code = '130'
        AND brand_id IS NULL
  );

-- =============================================================================
-- 2. Expand core.vendors (contact, address & country of origin)
-- =============================================================================
ALTER TABLE core.vendors
    ADD COLUMN account_number    TEXT,
    ADD COLUMN phone             TEXT,
    ADD COLUMN address           TEXT,
    ADD COLUMN city              TEXT,
    ADD COLUMN state_province    TEXT,
    ADD COLUMN postal_code       TEXT,
    ADD COLUMN country           TEXT,
    ADD COLUMN country_of_origin TEXT;

-- =============================================================================
-- 3. Expand core.purchase_orders & core.purchase_order_items
-- =============================================================================
ALTER TABLE core.purchase_orders
    ADD COLUMN shipped_at            TIMESTAMPTZ,
    ADD COLUMN reconciled_at         TIMESTAMPTZ,
    ADD COLUMN transit_method        TEXT,
    ADD COLUMN tracking_number       TEXT,
    ADD COLUMN vendor_invoice_number TEXT,
    ADD COLUMN vendor_shipping_cents BIGINT NOT NULL DEFAULT 0
                                     CHECK (vendor_shipping_cents >= 0),
    ADD COLUMN payment_notes         TEXT;

-- Ensure purchase_orders.status CHECK explicitly covers all 6 lifecycle states
DO $$
DECLARE
    v_conname TEXT;
BEGIN
    SELECT conname INTO v_conname
    FROM pg_constraint
    WHERE conrelid = 'core.purchase_orders'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%status%';

    IF v_conname IS NOT NULL THEN
        EXECUTE format('ALTER TABLE core.purchase_orders DROP CONSTRAINT %I', v_conname);
    END IF;
END
$$;

ALTER TABLE core.purchase_orders
    ADD CONSTRAINT chk_purchase_orders_status
    CHECK (status IN (
        'draft',
        'submitted',
        'in_transit',
        'partially_received',
        'received',
        'cancelled'
    ));

ALTER TABLE core.purchase_order_items
    ADD COLUMN expected_unit_cost_cents BIGINT CHECK (expected_unit_cost_cents IS NULL OR expected_unit_cost_cents >= 0),
    ADD COLUMN actual_unit_cost_cents   BIGINT CHECK (actual_unit_cost_cents IS NULL OR actual_unit_cost_cents >= 0),
    ADD COLUMN qty_backordered          INTEGER NOT NULL DEFAULT 0 CHECK (qty_backordered >= 0),
    ADD COLUMN line_description         TEXT;

-- =============================================================================
-- 4. Create core.po_shipments (Modern Partial-Shipment Model) & link po_receipts
-- =============================================================================
CREATE TABLE core.po_shipments (
    id                    UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    purchase_order_id     UUID        NOT NULL REFERENCES core.purchase_orders(id) ON DELETE CASCADE,
    shipment_number       SMALLINT    NOT NULL DEFAULT 1 CHECK (shipment_number > 0),
    legacy_po_number      TEXT,
    transit_method        TEXT,
    tracking_number       TEXT,
    vendor_invoice_number TEXT,
    currency              CHAR(3)     NOT NULL DEFAULT 'USD',
    vendor_shipping_cents BIGINT      NOT NULL DEFAULT 0 CHECK (vendor_shipping_cents >= 0),
    shipped_at            TIMESTAMPTZ,
    expected_at           TIMESTAMPTZ,
    received_at           TIMESTAMPTZ,
    reconciled_at         TIMESTAMPTZ,
    notes                 TEXT,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_po_shipments_po_number UNIQUE (purchase_order_id, shipment_number)
);

CREATE UNIQUE INDEX idx_po_shipments_legacy_po_number
    ON core.po_shipments (legacy_po_number)
    WHERE legacy_po_number IS NOT NULL;

CREATE INDEX idx_po_shipments_purchase_order
    ON core.po_shipments (purchase_order_id, shipment_number);

CREATE TRIGGER trg_po_shipments_set_updated_at
    BEFORE UPDATE ON core.po_shipments
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- Ensure po_receipts.ledger_id is nullable so closed historical PO receipts
-- can be recorded without mutating live opening inventory, and link po_shipment_id.
ALTER TABLE core.po_receipts
    ALTER COLUMN ledger_id DROP NOT NULL,
    ADD COLUMN po_shipment_id UUID REFERENCES core.po_shipments(id) ON DELETE SET NULL;

CREATE INDEX idx_po_receipts_shipment
    ON core.po_receipts (po_shipment_id)
    WHERE po_shipment_id IS NOT NULL;

-- =============================================================================
-- 5. Create core.po_payments (Replaces Negative Access Deposit POs)
-- =============================================================================
CREATE TABLE core.po_payments (
    id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    vendor_id         UUID        NOT NULL REFERENCES core.vendors(id) ON DELETE RESTRICT,
    purchase_order_id UUID        REFERENCES core.purchase_orders(id) ON DELETE SET NULL,
    legacy_po_number  TEXT,
    payment_type      TEXT        NOT NULL
                                  CHECK (payment_type IN (
                                      'deposit',
                                      'balance',
                                      'credit_memo',
                                      'refund'
                                  )),
    invoice_number    TEXT,
    currency          CHAR(3)     NOT NULL DEFAULT 'USD',
    amount_cents      BIGINT      NOT NULL CHECK (amount_cents > 0),
    paid_at           TIMESTAMPTZ,
    reconciled_at     TIMESTAMPTZ,
    description       TEXT,
    notes             TEXT,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_po_payments_vendor_paid
    ON core.po_payments (vendor_id, paid_at DESC);

CREATE INDEX idx_po_payments_purchase_order
    ON core.po_payments (purchase_order_id)
    WHERE purchase_order_id IS NOT NULL;

CREATE INDEX idx_po_payments_legacy_po_number
    ON core.po_payments (legacy_po_number)
    WHERE legacy_po_number IS NOT NULL;

CREATE TRIGGER trg_po_payments_set_updated_at
    BEFORE UPDATE ON core.po_payments
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- =============================================================================
-- 6. Create core.po_landed_costs (Ocean Freight, Duties & Brokerage Bills)
-- =============================================================================
CREATE TABLE core.po_landed_costs (
    id                UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    purchase_order_id UUID        NOT NULL REFERENCES core.purchase_orders(id) ON DELETE CASCADE,
    po_shipment_id    UUID        REFERENCES core.po_shipments(id) ON DELETE SET NULL,
    payee_vendor_id   UUID        REFERENCES core.vendors(id) ON DELETE RESTRICT,
    cost_type         TEXT        NOT NULL
                                  CHECK (cost_type IN (
                                      'ocean_freight',
                                      'air_freight',
                                      'duties_tariffs',
                                      'drayage_trucking',
                                      'brokerage_fee',
                                      'other'
                                  )),
    invoice_number    TEXT,
    currency          CHAR(3)     NOT NULL DEFAULT 'USD',
    amount_cents      BIGINT      NOT NULL CHECK (amount_cents >= 0),
    allocation_method TEXT        NOT NULL DEFAULT 'value'
                                  CHECK (allocation_method IN (
                                      'value',
                                      'weight',
                                      'quantity'
                                  )),
    paid_at           TIMESTAMPTZ,
    notes             TEXT,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_po_landed_costs_purchase_order
    ON core.po_landed_costs (purchase_order_id, cost_type);

CREATE INDEX idx_po_landed_costs_shipment
    ON core.po_landed_costs (po_shipment_id)
    WHERE po_shipment_id IS NOT NULL;

CREATE TRIGGER trg_po_landed_costs_set_updated_at
    BEFORE UPDATE ON core.po_landed_costs
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- =============================================================================
-- 7. Inventory Ledger Reasons & Portfolio / Cross-Brand Functions, Triggers & Views
-- =============================================================================

-- 7a. Add 'defective' and 'damaged' to core.inventory_ledger.reason CHECK.
--     Note: core.record_inventory_movement() (from 0003) relies directly on this CHECK
--     and on fk_inventory_ledger_location / core.enqueue_inventory_sync(), so it now
--     accepts portfolio-shared locations and 'defective'/'damaged' reasons automatically.
DO $$
DECLARE
    v_conname TEXT;
BEGIN
    SELECT conname INTO v_conname
    FROM pg_constraint
    WHERE conrelid = 'core.inventory_ledger'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%reason%';

    IF v_conname IS NOT NULL THEN
        EXECUTE format('ALTER TABLE core.inventory_ledger DROP CONSTRAINT %I', v_conname);
    END IF;
END
$$;

ALTER TABLE core.inventory_ledger
    ADD CONSTRAINT chk_inventory_ledger_reason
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
        'fba_reconciliation',
        'defective',
        'damaged'
    ));

-- 7b. Update core.sync_po_incoming_inventory() to use each PO item's brand_id
--     so portfolio-shared POs (NEW.brand_id IS NULL) update incoming across brands.
CREATE OR REPLACE FUNCTION core.sync_po_incoming_inventory()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_item RECORD;
BEGIN
    -- Draft -> Submitted/In-Transit/Partially-Received: add open quantities to incoming
    IF OLD.status = 'draft' AND NEW.status IN ('submitted', 'in_transit', 'partially_received') THEN
        FOR v_item IN
            SELECT variant_id, brand_id, (qty_ordered - qty_received) AS open_qty
            FROM core.purchase_order_items
            WHERE purchase_order_id = NEW.id
              AND qty_ordered > qty_received
        LOOP
            INSERT INTO core.inventory_levels (
                variant_id, location_id, brand_id, incoming, updated_at
            )
            VALUES (
                v_item.variant_id, NEW.destination_location_id, v_item.brand_id, v_item.open_qty, NOW()
            )
            ON CONFLICT (variant_id, location_id) DO UPDATE
            SET incoming   = core.inventory_levels.incoming + EXCLUDED.incoming,
                updated_at = NOW();
        END LOOP;

    -- Open PO -> Cancelled: remove remaining unreceived quantities from incoming
    ELSIF OLD.status IN ('submitted', 'in_transit', 'partially_received')
      AND NEW.status = 'cancelled' THEN
        FOR v_item IN
            SELECT variant_id, brand_id, (qty_ordered - qty_received) AS open_qty
            FROM core.purchase_order_items
            WHERE purchase_order_id = NEW.id
              AND qty_ordered > qty_received
        LOOP
            UPDATE core.inventory_levels
            SET incoming   = GREATEST(incoming - v_item.open_qty, 0),
                updated_at = NOW()
            WHERE variant_id  = v_item.variant_id
              AND location_id = NEW.destination_location_id
              AND brand_id    = v_item.brand_id;
        END LOOP;
    END IF;

    RETURN NEW;
END;
$$;

-- 7c. Update core.enqueue_inventory_sync() for portfolio-shared internal_master
--     locations AND cross-brand channel listings: pushes stock updates to EVERY
--     active channel listing for p_variant_id regardless of storefront brand.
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
      AND (brand_id IS NULL OR brand_id = p_brand_id);

    -- Never push outbound stock updates from marketplace_managed locations (e.g., Amazon FBA)
    IF v_authority IS DISTINCT FROM 'internal_master' THEN
        RETURN 0;
    END IF;

    -- Aggregate available stock across active internal_master locations (brand-scoped or portfolio-shared)
    SELECT COALESCE(SUM(il.available), 0)::INTEGER
    INTO v_base_available
    FROM core.inventory_levels il
    JOIN core.locations l
      ON l.id = il.location_id
     AND (l.brand_id IS NULL OR l.brand_id = il.brand_id)
    WHERE il.brand_id = p_brand_id
      AND il.variant_id = p_variant_id
      AND l.is_active = TRUE
      AND l.inventory_authority = 'internal_master';

    -- Match EVERY active, sync-enabled, non-FBA listing for p_variant_id across ALL brands
    FOR v_listing IN
        SELECT
            cl.channel_id,
            cl.safety_stock_override,
            sc.brand_id AS channel_brand_id
        FROM core.channel_listings cl
        JOIN core.sales_channels sc
          ON sc.id = cl.channel_id
        WHERE cl.variant_id = p_variant_id
          AND cl.status = 'active'
          AND cl.sync_inventory = TRUE
          AND COALESCE(cl.fulfillment_channel, '') <> 'FBA'
          AND sc.is_active = TRUE
          AND (p_exclude_channel_id IS NULL OR cl.channel_id <> p_exclude_channel_id)
    LOOP
        v_target_qty := GREATEST(v_base_available - COALESCE(v_listing.safety_stock_override, 0), 0);

        UPDATE core.inventory_sync_outbox
        SET status     = 'superseded',
            updated_at = NOW()
        WHERE channel_id  = v_listing.channel_id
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
            v_listing.channel_brand_id,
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

-- 7d. Upgrade core.receive_po_item() for portfolio-shared POs/locations,
--     optional p_po_shipment_id, and partially_received status.
DROP FUNCTION IF EXISTS core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ);

CREATE OR REPLACE FUNCTION core.receive_po_item(
    p_po_item_id      UUID,
    p_qty_received    INTEGER,
    p_idempotency_key TEXT,
    p_received_by     TEXT        DEFAULT NULL,
    p_notes           TEXT        DEFAULT NULL,
    p_received_at     TIMESTAMPTZ DEFAULT NOW(),
    p_po_shipment_id  UUID        DEFAULT NULL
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

    IF p_po_shipment_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1
            FROM core.po_shipments s
            WHERE s.id = p_po_shipment_id
              AND s.purchase_order_id = v_po.id
        ) THEN
            RAISE EXCEPTION 'PO shipment % does not belong to PO %', p_po_shipment_id, v_po.po_number;
        END IF;
    END IF;

    IF (v_poi.qty_received + p_qty_received) > v_poi.qty_ordered THEN
        RAISE EXCEPTION
            'Receiving % units for PO % exceeds remaining open quantity (% ordered, % already received)',
            p_qty_received, v_po.po_number, v_poi.qty_ordered, v_poi.qty_received;
    END IF;

    v_unit_landed_cost :=
        COALESCE(v_poi.actual_unit_cost_cents, v_poi.unit_cost_cents)
        + v_poi.allocated_landed_cost_cents;

    -- Use v_poi.brand_id (item brand) so portfolio-shared container POs work cleanly across brands
    SELECT *
    INTO v_move
    FROM core.record_inventory_movement(
        p_brand_id        => v_poi.brand_id,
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

    -- Log PO receipt event linked to optional partial shipment
    INSERT INTO core.po_receipts (
        brand_id,
        po_item_id,
        po_shipment_id,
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
        v_poi.brand_id,
        v_poi.id,
        p_po_shipment_id,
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

    -- Increment PO item received count and reduce backorder balance if tracked
    UPDATE core.purchase_order_items
    SET qty_received    = qty_received + p_qty_received,
        qty_backordered = GREATEST(qty_backordered - p_qty_received, 0),
        updated_at      = NOW()
    WHERE id = v_poi.id;

    -- Decrement incoming stock on destination location for item's brand
    UPDATE core.inventory_levels
    SET incoming   = GREATEST(incoming - p_qty_received, 0),
        updated_at = NOW()
    WHERE variant_id  = v_poi.variant_id
      AND location_id = v_po.destination_location_id
      AND brand_id    = v_poi.brand_id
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

-- 7e. Update analytics.v_inventory_reorder_alerts so portfolio-shared vendors
--     and locations (brand_id IS NULL) join cleanly without dropping rows.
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
     AND (l.brand_id IS NULL OR l.brand_id = il.brand_id)
    WHERE l.is_active = TRUE
    GROUP BY il.brand_id, il.variant_id
),
velocity_30d AS (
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
     AND (v.brand_id IS NULL OR v.brand_id = vs.brand_id)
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

-- =============================================================================
-- 8. Row-Level Security & Strict Role Privileges for New Tables & Functions
-- =============================================================================
ALTER TABLE core.po_shipments    ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.po_payments     ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.po_landed_costs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON core.po_shipments, core.po_payments, core.po_landed_costs FROM PUBLIC;
REVOKE ALL ON FUNCTION core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        REVOKE ALL ON core.po_shipments, core.po_payments, core.po_landed_costs FROM anon;
        REVOKE ALL ON FUNCTION core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID) FROM anon;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        REVOKE ALL ON core.po_shipments, core.po_payments, core.po_landed_costs FROM authenticated;
        REVOKE ALL ON FUNCTION core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID) FROM authenticated;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'agent_analyst') THEN
        REVOKE ALL ON core.po_shipments, core.po_payments, core.po_landed_costs FROM agent_analyst;
        REVOKE ALL ON FUNCTION core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID) FROM agent_analyst;
        GRANT SELECT ON analytics.v_inventory_reorder_alerts TO agent_analyst;
    END IF;

    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        GRANT ALL ON core.po_shipments, core.po_payments, core.po_landed_costs TO service_role;
        GRANT EXECUTE ON FUNCTION core.receive_po_item(UUID, INTEGER, TEXT, TEXT, TEXT, TIMESTAMPTZ, UUID) TO service_role;
        GRANT SELECT ON analytics.v_inventory_reorder_alerts TO service_role;
    END IF;
END
$$;
