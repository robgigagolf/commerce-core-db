#!/usr/bin/env node
/**
 * Idempotent multi-brand CLI importer for Purchase Orders, Partial Shipments,
 * Historical PO Receipts, and Vendor Deposits into Commerce Core DB (Supabase PostgreSQL).
 *
 * Supports the MS Access multi-brand export (e.g., data/imports/MitFitPOExport_3.csv)
 * as well as clean normalized PO CSVs:
 *   - Ensures portfolio brands: mitfit, gigagolf, pursuit, ashley-elaine
 *   - Promotes/upserts portfolio-shared vendors (brand_id IS NULL) and MAIN-WH
 *   - Stubs missing non-MitFit SKUs into core.products, core.product_variants, and core.vendor_skus
 *   - Routes negative-price blank-SKU deposit rows into core.po_payments (never core.purchase_orders)
 *   - Collapses backorder split POs (BO from PO populated) onto parent PO as Shipment #2+ in core.po_shipments
 *   - Imports closed historical POs (Date Rec populated) directly into core.purchase_orders,
 *     core.purchase_order_items, core.po_shipments, and core.po_receipts WITHOUT mutating live on_hand stock
 *   - Imports open POs (Date Rec blank) as draft -> items -> subtotal -> submitted/in_transit so
 *     trg_purchase_orders_sync_incoming automatically populates core.inventory_levels.incoming
 *
 * Usage:
 *   npm run import:pos -- --file data/imports/MitFitPOExport_3.csv [--dry-run]
 */

import {
  cleanStr,
  createDbClient,
  formatCentsUsd,
  formatPostalCode,
  getField,
  loadEnv,
  parseCliArgs,
  parseIntSafe,
  parseTimestamp,
  parseUsdToCents,
  readCsvRows,
} from './lib/import-utils.mjs';

// =============================================================================
// Portfolio Brand Topology & SKU-to-Brand Routing Rules
// =============================================================================
const PORTFOLIO_BRANDS = [
  { slug: 'mitfit', name: 'MitFit' },
  { slug: 'gigagolf', name: 'GigaGolf' },
  { slug: 'pursuit', name: 'Pursuit' },
  { slug: 'ashley-elaine', name: 'Ashley Elaine' },
];

const SKU_BRAND_RULES = [
  { match: (sku) => /^HC-601-/i.test(sku), brandSlug: 'mitfit' },
  { match: (sku) => /^SB-T4-PT$/i.test(sku), brandSlug: 'pursuit' },
  { match: (sku) => /^(HC-402|HC-501|SB-T4)-/i.test(sku), brandSlug: 'gigagolf' },
];

const DEFAULT_BRAND_SLUG = 'gigagolf';

const US_STATE_CODES = new Set([
  'AL', 'AK', 'AZ', 'AR', 'CA', 'CO', 'CT', 'DE', 'FL', 'GA',
  'HI', 'ID', 'IL', 'IN', 'IA', 'KS', 'KY', 'LA', 'ME', 'MD',
  'MA', 'MI', 'MN', 'MS', 'MO', 'MT', 'NE', 'NV', 'NH', 'NJ',
  'NM', 'NY', 'NC', 'ND', 'OH', 'OK', 'OR', 'PA', 'RI', 'SC',
  'SD', 'TN', 'TX', 'UT', 'VT', 'VA', 'WA', 'WV', 'WI', 'WY',
  'DC',
]);

const ALLOWED_OPEN_STATUSES = new Set(['draft', 'submitted', 'in_transit']);
const USAGE = 'npm run import:pos -- --file data/imports/MitFitPOExport_3.csv [--dry-run]';

function resolveBrandSlugForSku(sku) {
  for (const rule of SKU_BRAND_RULES) {
    if (rule.match(sku)) return rule.brandSlug;
  }
  return DEFAULT_BRAND_SLUG;
}

function deriveProductFamilyCode(sku) {
  const m = /^([A-Z0-9]+-[A-Z0-9]+)/i.exec(sku);
  return m ? m[1].toUpperCase() : sku.toUpperCase();
}

function resolveVendorCountryFields({ vendorCode, stateProvince, rawCountry, rawCountryOfOrigin }) {
  const stateUpper = stateProvince ? stateProvince.trim().toUpperCase() : null;
  const countryUpper = rawCountry ? rawCountry.trim().toUpperCase() : null;
  const originUpper = rawCountryOfOrigin ? rawCountryOfOrigin.trim().toUpperCase() : null;

  let country = countryUpper;
  let countryOfOrigin = originUpper;

  // In Access exports (e.g., vendor 130 GoStar in Barrington, RI), the single Country
  // column often holds the factory origin ("CHINA") while the mailing address is a US state.
  if (stateUpper && US_STATE_CODES.has(stateUpper)) {
    if (!countryOfOrigin && countryUpper && !['US', 'USA', 'UNITED STATES'].includes(countryUpper)) {
      countryOfOrigin = countryUpper;
    }
    country = 'US';
  } else if (countryUpper === 'USA' || countryUpper === 'UNITED STATES') {
    country = 'US';
  }

  // Explicit guarantee for GoStar Sporting Goods (vendor 130)
  if (vendorCode === '130') {
    if (!countryOfOrigin) countryOfOrigin = 'CHINA';
    if (!country) country = 'US';
  }

  return { country, countryOfOrigin };
}

function normalizeOpenStatus(rawStatus, shippedAt, rowNum, poNumber) {
  if (rawStatus) {
    const norm = rawStatus.trim().toLowerCase().replace(/[\s-]+/g, '_');
    if (ALLOWED_OPEN_STATUSES.has(norm)) {
      return norm;
    }
    throw new Error(
      `Row ${rowNum} (PO ${poNumber}): unsupported open PO status "${rawStatus}". Allowed: draft, submitted, in_transit.`
    );
  }
  return shippedAt ? 'in_transit' : 'submitted';
}

function normalizeCsvRow(row) {
  const { rowNum } = row;

  const poNumber = getField(row, ['PurchaseOrderID', 'po_number', 'po_num', 'po']);
  if (!poNumber) {
    throw new Error(`Row ${rowNum}: missing required PO number ("PurchaseOrderID" or "po_number").`);
  }

  const boFromPo = getField(row, ['BO from PO', 'BOFromPO', 'bo_from_po', 'parent_po_number']);

  const vendorCode = getField(row, [
    'SupplierID', 'Supplier ID', 'VendorID', 'Vendor ID', 'VendorCode', 'VenderID', 'Vender ID', 'vendor_code', 'vender_code',
  ]);
  if (!vendorCode) {
    throw new Error(
      `Row ${rowNum} (PO ${poNumber}): missing required vendor code ("SupplierID", "VendorID", or "vendor_code").`
    );
  }

  const vendorName = getField(row, [
    'SupplierName', 'Supplier Name', 'VendorName', 'Vendor Name', 'CompanyName', 'Vendor', 'vendor_name', 'vender_name',
  ]);
  const vendorAccountNumber = getField(row, [
    'Account Number', 'AccountNumber', 'AccountNo', 'Account #', 'account_number',
  ]);
  const vendorContactName = getField(row, ['ContactName', 'Contact Name', 'contact_name']);
  const vendorContactEmail = getField(row, ['EmailAddress', 'Email Address', 'ContactEmail', 'contact_email', 'email']);
  const vendorPhone = getField(row, ['PhoneNumber', 'Phone Number', 'Phone', 'phone']);
  const vendorAddress = getField(row, ['Address', 'Address1', 'Street', 'address']);
  const vendorCity = getField(row, ['City', 'city']);
  const vendorState = getField(row, [
    'StateOrProvince', 'State Or Province', 'State', 'StateProvince', 'State/Province', 'state_province',
  ]);
  const vendorPostalCode = formatPostalCode(
    getField(row, ['PostalCode', 'Postal Code', 'Zip', 'ZipCode', 'Zip Code', 'postal_code'])
  );
  const rawCountry = getField(row, ['Country', 'country']);
  const rawCountryOfOrigin = getField(row, [
    'CountryOfOrigin', 'Country of Origin', 'Origin', 'country_of_origin',
  ]);
  const { country: vendorCountry, countryOfOrigin: vendorCountryOfOrigin } =
    resolveVendorCountryFields({
      vendorCode,
      stateProvince: vendorState,
      rawCountry,
      rawCountryOfOrigin,
    });

  const rawSku = getField(row, ['ComModelNumber', 'ModelNumber', 'Model Number', 'sku']);
  // Access exports sometimes encode blank deposit model numbers as "NA" or "N/A"
  const sku = rawSku && !/^n\/?a$/i.test(rawSku) ? rawSku : null;
  const lineDescription = getField(row, [
    'Desc', 'Description', 'ItemDesc', 'Item Description', 'line_description',
  ]);

  const priceExpectedCents = parseUsdToCents(
    getField(row, [
      'PriceExpected', 'Price Expected', 'ExpectedPrice',
      'expected_unit_cost_usd', 'unit_cost_usd', 'vendor_unit_cost_usd',
    ]),
    'PriceExpected',
    rowNum,
    { allowNull: true, allowNegative: false }
  );

  const priceChargedCents = parseUsdToCents(
    getField(row, [
      'PriceCharged', 'Price Charged', 'ChargedPrice', 'ActualPrice', 'actual_unit_cost_usd',
    ]),
    'PriceCharged',
    rowNum,
    { allowNull: true, allowNegative: true }
  );

  // Deposit row detection: ComModelNumber blank (or "NA") AND PriceCharged < 0
  const isDepositRow = !sku && priceChargedCents !== null && priceChargedCents < 0;

  const qtyOrdered = parseIntSafe(
    getField(row, ['Quantity Ordered', 'QuantityOrdered', 'QtyOrdered', 'Qty Ordered', 'qty_ordered', 'quantity', 'qty']),
    'Quantity Ordered',
    rowNum,
    { defaultVal: isDepositRow ? 0 : null, min: 0 }
  );

  const qtyBackordered = parseIntSafe(
    getField(row, ['Backorder Quantity', 'BackorderQuantity', 'BackorderQty', 'BO Qty', 'BOQty', 'qty_backordered']),
    'Backorder Quantity',
    rowNum,
    { defaultVal: 0, min: 0 }
  );

  const numReceivedRaw = parseIntSafe(
    getField(row, ['NumReceived', 'Num Received', 'num_received']),
    'NumReceived',
    rowNum,
    { defaultVal: null, min: 0 }
  );

  const allocatedLandedCostCents = parseUsdToCents(
    getField(row, ['allocated_landed_cost_usd']),
    'allocated_landed_cost_usd',
    rowNum,
    { defaultVal: 0 }
  );

  const orderedAt = parseTimestamp(
    getField(row, ['DateOrdered', 'Date Ordered', 'ordered_at', 'order_date']),
    'DateOrdered',
    rowNum
  );
  const shippedAt = parseTimestamp(
    getField(row, ['DateShipped', 'Date Shipped', 'shipped_at']),
    'DateShipped',
    rowNum
  );
  const expectedAt = parseTimestamp(
    getField(row, ['DateExpectedLatest', 'DateExpected', 'Expected Date', 'expected_at', 'expected_date', 'eta']),
    'DateExpectedLatest',
    rowNum
  );
  const receivedAt = parseTimestamp(
    getField(row, ['Date Rec', 'DateRec', 'Date Received', 'received_at']),
    'Date Rec',
    rowNum
  );
  const reconciledAt = parseTimestamp(
    getField(row, ['Reconcile date', 'Reconcile Date', 'ReconciledDate', 'reconciled_at']),
    'Reconcile date',
    rowNum
  );

  const transitMethod = getField(row, [
    'TransitMethod', 'Transit Method', 'ShipVia', 'Ship Via', 'transit_method',
  ]);
  const trackingNumber = getField(row, [
    'TrackingNum', 'TrackingNumber', 'Tracking Number', 'Tracking', 'tracking_number',
  ]);
  const vendorInvoiceNumber = getField(row, [
    'Invoice Number', 'InvoiceNumber', 'VendorInvoice', 'Vendor Invoice', 'Invoice', 'vendor_invoice_number', 'invoice_number',
  ]);
  const vendorShippingCents = parseUsdToCents(
    getField(row, [
      'Shipping', 'ShippingCost', 'Shipping Cost', 'VendorShipping', 'vendor_shipping_usd',
    ]),
    'Shipping',
    rowNum,
    { defaultVal: 0 }
  );
  const freightCents = parseUsdToCents(getField(row, ['freight_usd']), 'freight_usd', rowNum, {
    defaultVal: 0,
  });
  const dutiesTariffsCents = parseUsdToCents(
    getField(row, ['duties_tariffs_usd', 'duties_usd']),
    'duties_tariffs_usd',
    rowNum,
    { defaultVal: 0 }
  );
  const otherFeesCents = parseUsdToCents(
    getField(row, ['other_fees_usd']),
    'other_fees_usd',
    rowNum,
    { defaultVal: 0 }
  );
  const paymentNotes = getField(row, ['PaymentNotes', 'Payment Notes', 'Payment', 'payment_notes']);
  const notes = getField(row, ['Notes', 'PONotes', 'PO Notes', 'Comments', 'notes']);
  const destinationLocationCode =
    getField(row, ['destination_location_code', 'location_code']) ?? 'MAIN-WH';
  const rawStatus = getField(row, ['status', 'po_status']);
  const vendorSkuSnapshot = getField(row, ['vendor_sku', 'vendor_sku_snapshot', 'vender_sku']);

  const currency = (getField(row, ['currency']) ?? 'USD').toUpperCase();
  if (currency.length !== 3) {
    throw new Error(`Row ${rowNum} (PO ${poNumber}): currency "${currency}" must be 3-letter ISO-4217.`);
  }

  return {
    rowNum,
    poNumber,
    boFromPo,
    isDepositRow,
    vendor: {
      code: vendorCode,
      name: vendorName,
      accountNumber: vendorAccountNumber,
      contactName: vendorContactName,
      contactEmail: vendorContactEmail,
      phone: vendorPhone,
      address: vendorAddress,
      city: vendorCity,
      stateProvince: vendorState,
      postalCode: vendorPostalCode,
      country: vendorCountry,
      countryOfOrigin: vendorCountryOfOrigin,
    },
    destinationLocationCode,
    currency,
    rawStatus,
    orderedAt,
    shippedAt,
    expectedAt,
    receivedAt,
    reconciledAt,
    transitMethod,
    trackingNumber,
    vendorInvoiceNumber,
    vendorShippingCents,
    freightCents,
    dutiesTariffsCents,
    otherFeesCents,
    paymentNotes,
    notes,
    sku,
    vendorSkuSnapshot,
    lineDescription,
    qtyOrdered,
    qtyBackordered,
    numReceivedRaw,
    priceExpectedCents,
    priceChargedCents,
    allocatedLandedCostCents,
  };
}

async function ensurePortfolioBrands(client) {
  const brandMap = new Map();
  for (const b of PORTFOLIO_BRANDS) {
    const res = await client.query(
      `
      INSERT INTO core.brands (slug, name, default_currency, timezone, is_active)
      VALUES ($1, $2, 'USD', 'America/New_York', TRUE)
      ON CONFLICT (slug) DO UPDATE
      SET name       = EXCLUDED.name,
          updated_at = NOW()
      RETURNING id, slug, name
      `,
      [b.slug, b.name]
    );
    brandMap.set(b.slug, res.rows[0].id);
  }
  return brandMap;
}

/**
 * Ensure destination location exists; promote MAIN-WH to portfolio-shared (brand_id = NULL)
 * so MitFit, GigaGolf, and Pursuit Golf inventory all share the physical warehouse cleanly.
 */
async function ensureSharedLocation(client, code) {
  const existing = await client.query(
    `
    SELECT id, brand_id
    FROM core.locations
    WHERE code = $1
    ORDER BY (brand_id IS NULL) DESC, created_at ASC
    LIMIT 1
    `,
    [code]
  );

  if (existing.rows.length > 0) {
    const loc = existing.rows[0];
    if (code === 'MAIN-WH' && loc.brand_id !== null) {
      await client.query(
        `
        UPDATE core.locations
        SET brand_id            = NULL,
            location_type       = 'warehouse',
            inventory_authority = 'internal_master',
            is_active           = TRUE,
            updated_at          = NOW()
        WHERE id = $1
        `,
        [loc.id]
      );
    }
    return loc.id;
  }

  if (code === 'MAIN-WH') {
    const inserted = await client.query(
      `
      INSERT INTO core.locations (
          brand_id, code, name, location_type, inventory_authority, country_code, is_active
      )
      VALUES (NULL, 'MAIN-WH', 'Portfolio Main Warehouse', 'warehouse', 'internal_master', 'US', TRUE)
      RETURNING id
      `
    );
    return inserted.rows[0].id;
  }

  throw new Error(`Destination location "${code}" not found in core.locations.`);
}

/**
 * Upsert vendor as portfolio-shared (brand_id = NULL), promoting an existing
 * brand-scoped vendor with the same code in-place so existing vendor_skus stay intact.
 */
async function upsertSharedVendor(client, vendorInfo, vendorCache) {
  const cached = vendorCache.get(vendorInfo.code);
  if (cached) return cached;

  const existing = await client.query(
    `
    SELECT id
    FROM core.vendors
    WHERE code = $1
    ORDER BY (brand_id IS NULL) DESC, created_at ASC
    LIMIT 1
    `,
    [vendorInfo.code]
  );

  let vendorId;
  if (existing.rows.length > 0) {
    vendorId = existing.rows[0].id;
    await client.query(
      `
      UPDATE core.vendors
      SET brand_id          = NULL,
          name              = COALESCE($2, name),
          account_number    = COALESCE($3, account_number),
          contact_name      = COALESCE($4, contact_name),
          contact_email     = COALESCE($5, contact_email),
          phone             = COALESCE($6, phone),
          address           = COALESCE($7, address),
          city              = COALESCE($8, city),
          state_province    = COALESCE($9, state_province),
          postal_code       = COALESCE($10, postal_code),
          country           = COALESCE($11, country),
          country_of_origin = COALESCE($12, country_of_origin),
          is_active         = TRUE,
          updated_at        = NOW()
      WHERE id = $1
      `,
      [
        vendorId,
        vendorInfo.name,
        vendorInfo.accountNumber,
        vendorInfo.contactName,
        vendorInfo.contactEmail,
        vendorInfo.phone,
        vendorInfo.address,
        vendorInfo.city,
        vendorInfo.stateProvince,
        vendorInfo.postalCode,
        vendorInfo.country,
        vendorInfo.countryOfOrigin,
      ]
    );
  } else {
    const inserted = await client.query(
      `
      INSERT INTO core.vendors (
          brand_id,
          code,
          name,
          account_number,
          contact_name,
          contact_email,
          phone,
          address,
          city,
          state_province,
          postal_code,
          country,
          country_of_origin,
          currency,
          is_active
      )
      VALUES (NULL, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, 'USD', TRUE)
      RETURNING id
      `,
      [
        vendorInfo.code,
        vendorInfo.name ?? vendorInfo.code,
        vendorInfo.accountNumber,
        vendorInfo.contactName,
        vendorInfo.contactEmail,
        vendorInfo.phone,
        vendorInfo.address,
        vendorInfo.city,
        vendorInfo.stateProvince,
        vendorInfo.postalCode,
        vendorInfo.country,
        vendorInfo.countryOfOrigin,
      ]
    );
    vendorId = inserted.rows[0].id;
  }

  vendorCache.set(vendorInfo.code, vendorId);
  return vendorId;
}

/**
 * Resolve an existing variant by SKU (preferring the routed brand) or idempotently
 * stub its parent product, variant, and preferred vendor_sku.
 */
async function resolveOrStubVariant(client, {
  sku,
  lineDescription,
  priceExpectedCents,
  priceChargedCents,
  vendorId,
  vendorSkuSnapshot,
  brandMap,
  variantCache,
  stats,
}) {
  const routedBrandSlug = resolveBrandSlugForSku(sku);
  const routedBrandId = brandMap.get(routedBrandSlug);
  const cacheKey = `${routedBrandId}:${sku}`;

  if (variantCache.has(cacheKey)) {
    return variantCache.get(cacheKey);
  }

  // First check routed brand, then fallback to any brand in case SKU already exists elsewhere
  const existing = await client.query(
    `
    SELECT
        pv.id,
        pv.brand_id,
        b.slug AS brand_slug,
        pv.sku,
        pv.current_cogs_cents,
        vs.vendor_sku,
        vs.unit_cost_cents AS vendor_sku_unit_cost_cents
    FROM core.product_variants pv
    JOIN core.brands b ON b.id = pv.brand_id
    LEFT JOIN core.vendor_skus vs
      ON vs.variant_id = pv.id
     AND vs.vendor_id = $3
    WHERE pv.sku = $1
    ORDER BY (pv.brand_id = $2) DESC, pv.created_at ASC
    LIMIT 1
    `,
    [sku, routedBrandId, vendorId]
  );

  if (existing.rows.length > 0) {
    const found = existing.rows[0];
    variantCache.set(cacheKey, found);
    return found;
  }

  // Not found -> idempotently stub parent core.products, core.product_variants, and core.vendor_skus
  const familyCode = deriveProductFamilyCode(sku);
  const initialCogsCents =
    priceExpectedCents ??
    (priceChargedCents !== null && priceChargedCents >= 0 ? priceChargedCents : 0);

  const prodRes = await client.query(
    `
    INSERT INTO core.products (
        brand_id, product_code, handle, title, status
    )
    VALUES ($1, $2, NULL, $3, 'active')
    ON CONFLICT (brand_id, product_code) WHERE product_code IS NOT NULL
    DO UPDATE SET updated_at = NOW()
    RETURNING id
    `,
    [routedBrandId, familyCode, `${familyCode} Component Family`]
  );
  const productId = prodRes.rows[0].id;

  const varRes = await client.query(
    `
    INSERT INTO core.product_variants (
        brand_id,
        product_id,
        sku,
        title,
        variant_type,
        currency,
        current_cogs_cents,
        track_inventory,
        is_active
    )
    VALUES ($1, $2, $3, $4, 'simple', 'USD', $5, TRUE, TRUE)
    ON CONFLICT (brand_id, sku) DO UPDATE
    SET updated_at = NOW()
    RETURNING id, brand_id, sku, current_cogs_cents
    `,
    [routedBrandId, productId, sku, lineDescription ?? sku, initialCogsCents]
  );
  const variantRow = varRes.rows[0];

  // Clear any competing preferred vendor before upserting preferred vendor_sku
  await client.query(
    `
    UPDATE core.vendor_skus
    SET is_preferred = FALSE, updated_at = NOW()
    WHERE variant_id = $1 AND vendor_id <> $2 AND is_preferred = TRUE
    `,
    [variantRow.id, vendorId]
  );

  await client.query(
    `
    INSERT INTO core.vendor_skus (
        brand_id,
        vendor_id,
        variant_id,
        vendor_sku,
        currency,
        unit_cost_cents,
        moq,
        case_pack_qty,
        target_cover_days,
        is_preferred
    )
    VALUES ($1, $2, $3, $4, 'USD', $5, 1, 1, 30, TRUE)
    ON CONFLICT (vendor_id, variant_id) DO UPDATE
    SET unit_cost_cents = EXCLUDED.unit_cost_cents,
        is_preferred    = TRUE,
        updated_at      = NOW()
    `,
    [routedBrandId, vendorId, variantRow.id, vendorSkuSnapshot ?? sku, initialCogsCents]
  );

  const stubbed = {
    id: variantRow.id,
    brand_id: routedBrandId,
    brand_slug: routedBrandSlug,
    sku: variantRow.sku,
    current_cogs_cents: variantRow.current_cogs_cents,
    vendor_sku: vendorSkuSnapshot ?? sku,
    vendor_sku_unit_cost_cents: initialCogsCents,
  };

  stats.stubbedSkus.push({ sku, brandSlug: routedBrandSlug, productCode: familyCode });
  stats.stubbedByBrand[routedBrandSlug] = (stats.stubbedByBrand[routedBrandSlug] ?? 0) + 1;
  if (routedBrandSlug === 'mitfit') {
    stats.warnings.push(
      `MitFit SKU "${sku}" was not in core.product_variants; stubbed under family "${familyCode}".`
    );
  }

  variantCache.set(cacheKey, stubbed);
  return stubbed;
}

function groupPoRows(rows, stats) {
  const groups = new Map();

  for (const r of rows) {
    if (!groups.has(r.poNumber)) {
      groups.set(r.poNumber, {
        poNumber: r.poNumber,
        boFromPo: r.boFromPo,
        vendor: { ...r.vendor },
        destinationLocationCode: r.destinationLocationCode,
        currency: r.currency,
        rawStatus: r.rawStatus,
        orderedAt: r.orderedAt,
        shippedAt: r.shippedAt,
        expectedAt: r.expectedAt,
        receivedAt: r.receivedAt,
        reconciledAt: r.reconciledAt,
        transitMethod: r.transitMethod,
        trackingNumber: r.trackingNumber,
        vendorInvoiceNumber: r.vendorInvoiceNumber,
        vendorShippingCents: r.vendorShippingCents,
        freightCents: r.freightCents,
        dutiesTariffsCents: r.dutiesTariffsCents,
        otherFeesCents: r.otherFeesCents,
        paymentNotes: r.paymentNotes,
        notes: r.notes,
        itemsBySku: new Map(),
      });
    }

    const g = groups.get(r.poNumber);

    // Fill first non-null header values across rows of the same PO
    if (!g.boFromPo && r.boFromPo) g.boFromPo = r.boFromPo;
    if (!g.orderedAt && r.orderedAt) g.orderedAt = r.orderedAt;
    if (!g.shippedAt && r.shippedAt) g.shippedAt = r.shippedAt;
    if (!g.expectedAt && r.expectedAt) g.expectedAt = r.expectedAt;
    if (!g.receivedAt && r.receivedAt) g.receivedAt = r.receivedAt;
    if (!g.reconciledAt && r.reconciledAt) g.reconciledAt = r.reconciledAt;
    if (!g.transitMethod && r.transitMethod) g.transitMethod = r.transitMethod;
    if (!g.trackingNumber && r.trackingNumber) g.trackingNumber = r.trackingNumber;
    if (!g.vendorInvoiceNumber && r.vendorInvoiceNumber) g.vendorInvoiceNumber = r.vendorInvoiceNumber;
    if (!g.paymentNotes && r.paymentNotes) g.paymentNotes = r.paymentNotes;
    if (!g.notes && r.notes) g.notes = r.notes;
    if (g.vendorShippingCents === 0 && r.vendorShippingCents > 0) {
      g.vendorShippingCents = r.vendorShippingCents;
    }
    if (g.freightCents === 0 && r.freightCents > 0) g.freightCents = r.freightCents;
    if (g.dutiesTariffsCents === 0 && r.dutiesTariffsCents > 0) {
      g.dutiesTariffsCents = r.dutiesTariffsCents;
    }
    if (g.otherFeesCents === 0 && r.otherFeesCents > 0) g.otherFeesCents = r.otherFeesCents;

    for (const [k, v] of Object.entries(r.vendor)) {
      if (!g.vendor[k] && v) g.vendor[k] = v;
    }

    if (r.qtyOrdered === null || r.qtyOrdered <= 0) {
      throw new Error(
        `Row ${r.rowNum} (PO ${r.poNumber}, SKU ${r.sku}): missing or non-positive "Quantity Ordered".`
      );
    }

    // Aggregate gracefully if Access exported duplicate SKU lines inside the same PO
    if (g.itemsBySku.has(r.sku)) {
      const existingLine = g.itemsBySku.get(r.sku);
      existingLine.qtyOrdered += r.qtyOrdered;
      existingLine.qtyBackordered += r.qtyBackordered;
      if (existingLine.priceExpectedCents === null && r.priceExpectedCents !== null) {
        existingLine.priceExpectedCents = r.priceExpectedCents;
      }
      if (existingLine.priceChargedCents === null && r.priceChargedCents !== null) {
        existingLine.priceChargedCents = r.priceChargedCents;
      }
      stats.warnings.push(
        `PO ${r.poNumber}: combined duplicate SKU line "${r.sku}" (row ${r.rowNum}) -> total qty_ordered=${existingLine.qtyOrdered}.`
      );
    } else {
      g.itemsBySku.set(r.sku, {
        rowNum: r.rowNum,
        sku: r.sku,
        vendorSkuSnapshot: r.vendorSkuSnapshot,
        lineDescription: r.lineDescription,
        qtyOrdered: r.qtyOrdered,
        qtyBackordered: r.qtyBackordered,
        priceExpectedCents: r.priceExpectedCents,
        priceChargedCents: r.priceChargedCents,
        allocatedLandedCostCents: r.allocatedLandedCostCents,
      });
    }
  }

  return Array.from(groups.values()).map((g) => ({
    ...g,
    items: Array.from(g.itemsBySku.values()),
  }));
}

async function main() {
  loadEnv();
  const { filePath, dryRun } = parseCliArgs(process.argv.slice(2), USAGE);
  const rawRows = readCsvRows(filePath);

  if (rawRows.length === 0) {
    console.log(`No data rows found in ${filePath}. Nothing to import.`);
    return;
  }

  const parsedRows = rawRows.map(normalizeCsvRow);

  const depositRows = [];
  const productRows = [];
  const stats = {
    rowsProcessed: parsedRows.length,
    brandsEnsured: PORTFOLIO_BRANDS.map((b) => b.slug),
    vendorsUpserted: new Set(),
    stubbedSkus: [],
    stubbedByBrand: {},
    historicalPosCreated: 0,
    historicalPosSkipped: 0,
    splitPosCollapsed: 0,
    splitPosSkipped: 0,
    openPosCreated: 0,
    openPosSkipped: 0,
    poItemsInserted: 0,
    shipmentsCreated: 0,
    receiptsInserted: 0,
    historicalUnitsReceived: 0,
    depositsInserted: 0,
    depositsSkipped: 0,
    totalDepositsCents: 0n,
    openPoIncomingUnitsAdded: 0,
    openPoValueCents: 0n,
    warnings: [],
  };

  for (const r of parsedRows) {
    if (r.isDepositRow) {
      depositRows.push(r);
    } else if (r.sku) {
      productRows.push(r);
    } else {
      stats.warnings.push(
        `Row ${r.rowNum} (PO ${r.poNumber}): blank ComModelNumber without negative PriceCharged; skipped.`
      );
    }
  }

  const allPoGroups = groupPoRows(productRows, stats);
  const parentPoGroups = allPoGroups.filter((g) => !g.boFromPo);
  const splitPoGroups = allPoGroups
    .filter((g) => Boolean(g.boFromPo))
    .sort((a, b) => {
      const da = a.receivedAt ?? a.orderedAt ?? '';
      const db = b.receivedAt ?? b.orderedAt ?? '';
      return da.localeCompare(db) || a.poNumber.localeCompare(b.poNumber);
    });

  const client = await createDbClient();

  try {
    await client.query('BEGIN');

    const brandMap = await ensurePortfolioBrands(client);
    const vendorCache = new Map();
    const locationCache = new Map();
    const variantCache = new Map();

    const getLocationId = async (code) => {
      if (!locationCache.has(code)) {
        locationCache.set(code, await ensureSharedLocation(client, code));
      }
      return locationCache.get(code);
    };

    // -------------------------------------------------------------------------
    // 1. Parent / Standalone POs (Historical Closed + Open POs)
    // -------------------------------------------------------------------------
    for (const po of parentPoGroups) {
      const vendorId = await upsertSharedVendor(client, po.vendor, vendorCache);
      stats.vendorsUpserted.add(po.vendor.code);

      const destinationLocationId = await getLocationId(po.destinationLocationCode);
      const isHistoricalClosed = Boolean(po.receivedAt);

      // Idempotency check across portfolio-shared or brand-scoped POs
      const existingPo = await client.query(
        `
        SELECT id, status
        FROM core.purchase_orders
        WHERE po_number = $1
        ORDER BY (brand_id IS NULL) DESC, created_at ASC
        LIMIT 1
        `,
        [po.poNumber]
      );

      if (existingPo.rows.length > 0) {
        if (isHistoricalClosed) {
          stats.historicalPosSkipped += 1;
        } else {
          stats.openPosSkipped += 1;
        }
        continue;
      }

      // Resolve / stub all SKUs on this PO up front
      const resolvedItems = [];
      for (const item of po.items) {
        const variant = await resolveOrStubVariant(client, {
          sku: item.sku,
          lineDescription: item.lineDescription,
          priceExpectedCents: item.priceExpectedCents,
          priceChargedCents: item.priceChargedCents,
          vendorId,
          vendorSkuSnapshot: item.vendorSkuSnapshot,
          brandMap,
          variantCache,
          stats,
        });
        resolvedItems.push({ ...item, variant });
      }

      if (isHistoricalClosed) {
        // ---------------------------------------------------------------------
        // 1A. Historical Closed PO (Date Rec populated) — NEVER touches live on_hand
        // ---------------------------------------------------------------------
        let subtotalCents = 0n;
        let hasRemainingBackorder = false;

        const preparedLines = resolvedItems.map((line) => {
          const shipmentQtyReceived = Math.max(line.qtyOrdered - line.qtyBackordered, 0);
          if (shipmentQtyReceived < line.qtyOrdered) {
            hasRemainingBackorder = true;
          }
          const actualCost =
            line.priceChargedCents !== null && line.priceChargedCents >= 0
              ? line.priceChargedCents
              : null;
          const expectedCost = line.priceExpectedCents;
          const unitCostCents =
            actualCost ??
            expectedCost ??
            (line.variant.vendor_sku_unit_cost_cents !== null
              ? Number(line.variant.vendor_sku_unit_cost_cents)
              : Number(line.variant.current_cogs_cents));

          subtotalCents += BigInt(line.qtyOrdered) * BigInt(unitCostCents);

          return {
            ...line,
            shipmentQtyReceived,
            actualCost,
            expectedCost,
            unitCostCents,
          };
        });

        const initialStatus = hasRemainingBackorder ? 'partially_received' : 'received';

        const poRes = await client.query(
          `
          INSERT INTO core.purchase_orders (
              brand_id,
              po_number,
              vendor_id,
              destination_location_id,
              status,
              currency,
              ordered_at,
              shipped_at,
              expected_at,
              received_at,
              reconciled_at,
              transit_method,
              tracking_number,
              vendor_invoice_number,
              subtotal_cents,
              vendor_shipping_cents,
              freight_cents,
              duties_tariffs_cents,
              other_fees_cents,
              payment_notes,
              notes,
              created_by
          )
          VALUES (
              NULL, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10,
              $11, $12, $13, $14, $15, $16, $17, $18, $19, $20, 'import-pos.mjs'
          )
          RETURNING id
          `,
          [
            po.poNumber,
            vendorId,
            destinationLocationId,
            initialStatus,
            po.currency,
            po.orderedAt,
            po.shippedAt,
            po.expectedAt,
            po.receivedAt,
            po.reconciledAt,
            po.transitMethod,
            po.trackingNumber,
            po.vendorInvoiceNumber,
            subtotalCents.toString(),
            po.vendorShippingCents,
            po.freightCents,
            po.dutiesTariffsCents,
            po.otherFeesCents,
            po.paymentNotes,
            po.notes,
          ]
        );
        const purchaseOrderId = poRes.rows[0].id;

        // Create Shipment #1 in core.po_shipments
        const shipRes = await client.query(
          `
          INSERT INTO core.po_shipments (
              purchase_order_id,
              shipment_number,
              legacy_po_number,
              transit_method,
              tracking_number,
              vendor_invoice_number,
              currency,
              vendor_shipping_cents,
              shipped_at,
              expected_at,
              received_at,
              reconciled_at,
              notes
          )
          VALUES ($1, 1, NULL, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
          RETURNING id
          `,
          [
            purchaseOrderId,
            po.transitMethod,
            po.trackingNumber,
            po.vendorInvoiceNumber,
            po.currency,
            po.vendorShippingCents,
            po.shippedAt,
            po.expectedAt,
            po.receivedAt,
            po.reconciledAt,
            po.notes,
          ]
        );
        const shipmentId = shipRes.rows[0].id;
        stats.shipmentsCreated += 1;

        for (const line of preparedLines) {
          const itemRes = await client.query(
            `
            INSERT INTO core.purchase_order_items (
                brand_id,
                purchase_order_id,
                variant_id,
                vendor_sku_snapshot,
                line_description,
                qty_ordered,
                qty_received,
                qty_backordered,
                currency,
                unit_cost_cents,
                expected_unit_cost_cents,
                actual_unit_cost_cents,
                allocated_landed_cost_cents
            )
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
            RETURNING id
            `,
            [
              line.variant.brand_id,
              purchaseOrderId,
              line.variant.id,
              line.vendorSkuSnapshot ?? line.variant.vendor_sku ?? line.sku,
              line.lineDescription,
              line.qtyOrdered,
              line.shipmentQtyReceived,
              line.qtyBackordered,
              po.currency,
              line.unitCostCents,
              line.expectedCost,
              line.actualCost,
              line.allocatedLandedCostCents,
            ]
          );
          const poItemId = itemRes.rows[0].id;
          stats.poItemsInserted += 1;

          if (line.shipmentQtyReceived > 0) {
            await client.query(
              `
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
              VALUES ($1, $2, $3, $4, $5, $6, NULL, $7, $8, 'import-pos.mjs', 'Historical PO import (opening stock untouched)')
              ON CONFLICT (idempotency_key) DO NOTHING
              `,
              [
                line.variant.brand_id,
                poItemId,
                shipmentId,
                line.shipmentQtyReceived,
                line.unitCostCents + line.allocatedLandedCostCents,
                po.currency,
                `hist-po:${po.poNumber}:ship1:${line.sku}`,
                po.receivedAt,
              ]
            );
            stats.receiptsInserted += 1;
            stats.historicalUnitsReceived += line.shipmentQtyReceived;
          }
        }

        stats.historicalPosCreated += 1;
      } else {
        // ---------------------------------------------------------------------
        // 1B. Open PO (Date Rec blank, e.g., PO 43177)
        //     Insert as 'draft' -> items -> subtotal -> transition status so
        //     trg_purchase_orders_sync_incoming populates inventory_levels.incoming.
        // ---------------------------------------------------------------------
        const targetStatus = normalizeOpenStatus(
          po.rawStatus,
          po.shippedAt,
          po.items[0].rowNum,
          po.poNumber
        );

        const poRes = await client.query(
          `
          INSERT INTO core.purchase_orders (
              brand_id,
              po_number,
              vendor_id,
              destination_location_id,
              status,
              currency,
              ordered_at,
              shipped_at,
              expected_at,
              reconciled_at,
              transit_method,
              tracking_number,
              vendor_invoice_number,
              subtotal_cents,
              vendor_shipping_cents,
              freight_cents,
              duties_tariffs_cents,
              other_fees_cents,
              payment_notes,
              notes,
              created_by
          )
          VALUES (
              NULL, $1, $2, $3, 'draft', $4, $5, $6, $7, $8,
              $9, $10, $11, 0, $12, $13, $14, $15, $16, $17, 'import-pos.mjs'
          )
          RETURNING id
          `,
          [
            po.poNumber,
            vendorId,
            destinationLocationId,
            po.currency,
            po.orderedAt,
            po.shippedAt,
            po.expectedAt,
            po.reconciledAt,
            po.transitMethod,
            po.trackingNumber,
            po.vendorInvoiceNumber,
            po.vendorShippingCents,
            po.freightCents,
            po.dutiesTariffsCents,
            po.otherFeesCents,
            po.paymentNotes,
            po.notes,
          ]
        );
        const purchaseOrderId = poRes.rows[0].id;

        let subtotalCents = 0n;
        let openPoUnits = 0;

        for (const line of resolvedItems) {
          const expectedCost =
            line.priceExpectedCents ??
            (line.variant.vendor_sku_unit_cost_cents !== null
              ? Number(line.variant.vendor_sku_unit_cost_cents)
              : Number(line.variant.current_cogs_cents));

          await client.query(
            `
            INSERT INTO core.purchase_order_items (
                brand_id,
                purchase_order_id,
                variant_id,
                vendor_sku_snapshot,
                line_description,
                qty_ordered,
                qty_received,
                qty_backordered,
                currency,
                unit_cost_cents,
                expected_unit_cost_cents,
                actual_unit_cost_cents,
                allocated_landed_cost_cents
            )
            VALUES ($1, $2, $3, $4, $5, $6, 0, $7, $8, $9, $10, NULL, $11)
            `,
            [
              line.variant.brand_id,
              purchaseOrderId,
              line.variant.id,
              line.vendorSkuSnapshot ?? line.variant.vendor_sku ?? line.sku,
              line.lineDescription,
              line.qtyOrdered,
              line.qtyBackordered,
              po.currency,
              expectedCost,
              line.priceExpectedCents,
              line.allocatedLandedCostCents,
            ]
          );

          subtotalCents += BigInt(line.qtyOrdered) * BigInt(expectedCost);
          openPoUnits += line.qtyOrdered;
          stats.poItemsInserted += 1;
        }

        // Update subtotal_cents while still 'draft'
        await client.query(
          `
          UPDATE core.purchase_orders
          SET subtotal_cents = $1,
              updated_at     = NOW()
          WHERE id = $2
          `,
          [subtotalCents.toString(), purchaseOrderId]
        );

        // Transition 'draft' -> 'submitted' / 'in_transit' to fire trg_purchase_orders_sync_incoming
        if (targetStatus !== 'draft') {
          await client.query(
            `
            UPDATE core.purchase_orders
            SET status     = $1,
                updated_at = NOW()
            WHERE id = $2
            `,
            [targetStatus, purchaseOrderId]
          );
          stats.openPoIncomingUnitsAdded += openPoUnits;
        }

        stats.openPosCreated += 1;
        stats.openPoValueCents +=
          subtotalCents +
          BigInt(po.vendorShippingCents) +
          BigInt(po.freightCents) +
          BigInt(po.dutiesTariffsCents) +
          BigInt(po.otherFeesCents);
      }
    }

    // -------------------------------------------------------------------------
    // 2. Collapsed Backorder Split POs (BO from PO populated, e.g., 42859 -> 42810)
    //    Never create a duplicate PO; attach as Shipment #2+ on parent PO.
    // -------------------------------------------------------------------------
    for (const splitPo of splitPoGroups) {
      const vendorId = await upsertSharedVendor(client, splitPo.vendor, vendorCache);
      stats.vendorsUpserted.add(splitPo.vendor.code);

      const parentRes = await client.query(
        `
        SELECT id, po_number, status, received_at, reconciled_at, vendor_shipping_cents
        FROM core.purchase_orders
        WHERE po_number = $1
        ORDER BY (brand_id IS NULL) DESC, created_at ASC
        LIMIT 1
        `,
        [splitPo.boFromPo]
      );

      if (parentRes.rows.length === 0) {
        throw new Error(
          `Split backorder PO "${splitPo.poNumber}" references parent PO "${splitPo.boFromPo}", which was not found in core.purchase_orders.`
        );
      }
      const parentPo = parentRes.rows[0];

      // Idempotency check: skip if this legacy split PO was already collapsed into core.po_shipments
      const existingShipment = await client.query(
        `
        SELECT id
        FROM core.po_shipments
        WHERE purchase_order_id = $1
          AND legacy_po_number = $2
        `,
        [parentPo.id, splitPo.poNumber]
      );

      if (existingShipment.rows.length > 0) {
        stats.splitPosSkipped += 1;
        continue;
      }

      const nextShipRes = await client.query(
        `
        SELECT COALESCE(MAX(shipment_number), 0)::SMALLINT + 1 AS next_num
        FROM core.po_shipments
        WHERE purchase_order_id = $1
        `,
        [parentPo.id]
      );
      const shipmentNumber = nextShipRes.rows[0].next_num;

      const shipRes = await client.query(
        `
        INSERT INTO core.po_shipments (
            purchase_order_id,
            shipment_number,
            legacy_po_number,
            transit_method,
            tracking_number,
            vendor_invoice_number,
            currency,
            vendor_shipping_cents,
            shipped_at,
            expected_at,
            received_at,
            reconciled_at,
            notes
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
        RETURNING id
        `,
        [
          parentPo.id,
          shipmentNumber,
          splitPo.poNumber,
          splitPo.transitMethod,
          splitPo.trackingNumber,
          splitPo.vendorInvoiceNumber,
          splitPo.currency,
          splitPo.vendorShippingCents,
          splitPo.shippedAt,
          splitPo.expectedAt,
          splitPo.receivedAt,
          splitPo.reconciledAt,
          splitPo.notes ?? `Collapsed from legacy backorder PO ${splitPo.poNumber}`,
        ]
      );
      const shipmentId = shipRes.rows[0].id;
      stats.shipmentsCreated += 1;

      const isSplitClosed = Boolean(splitPo.receivedAt);

      for (const item of splitPo.items) {
        const variant = await resolveOrStubVariant(client, {
          sku: item.sku,
          lineDescription: item.lineDescription,
          priceExpectedCents: item.priceExpectedCents,
          priceChargedCents: item.priceChargedCents,
          vendorId,
          vendorSkuSnapshot: item.vendorSkuSnapshot,
          brandMap,
          variantCache,
          stats,
        });

        const childReceivedQty = isSplitClosed
          ? Math.max(item.qtyOrdered - item.qtyBackordered, 0)
          : 0;

        const actualCost =
          item.priceChargedCents !== null && item.priceChargedCents >= 0
            ? item.priceChargedCents
            : null;
        const unitCostCents =
          actualCost ??
          item.priceExpectedCents ??
          (variant.vendor_sku_unit_cost_cents !== null
            ? Number(variant.vendor_sku_unit_cost_cents)
            : Number(variant.current_cogs_cents));

        // Find matching purchase_order_item on parent PO
        const parentItemRes = await client.query(
          `
          SELECT id, qty_ordered, qty_received, qty_backordered
          FROM core.purchase_order_items
          WHERE purchase_order_id = $1
            AND variant_id = $2
          `,
          [parentPo.id, variant.id]
        );

        let parentPoItemId;
        if (parentItemRes.rows.length > 0) {
          const parentItem = parentItemRes.rows[0];
          parentPoItemId = parentItem.id;
          const updatedQtyReceived = parentItem.qty_received + childReceivedQty;
          const updatedQtyOrdered = Math.max(parentItem.qty_ordered, updatedQtyReceived);
          const updatedQtyBackordered = Math.max(parentItem.qty_backordered - childReceivedQty, 0);

          if (updatedQtyOrdered > parentItem.qty_ordered) {
            stats.warnings.push(
              `Collapsed PO ${splitPo.poNumber} -> ${parentPo.po_number} (SKU ${item.sku}): cumulative received (${updatedQtyReceived}) exceeded parent ordered (${parentItem.qty_ordered}); adjusted parent qty_ordered to match.`
            );
          }

          await client.query(
            `
            UPDATE core.purchase_order_items
            SET qty_ordered            = $2,
                qty_received           = $3,
                qty_backordered        = $4,
                actual_unit_cost_cents = COALESCE(actual_unit_cost_cents, $5),
                updated_at             = NOW()
            WHERE id = $1
            `,
            [
              parentPoItemId,
              updatedQtyOrdered,
              updatedQtyReceived,
              updatedQtyBackordered,
              actualCost,
            ]
          );
        } else {
          // Edge case: split PO contained a SKU not originally on parent PO
          const insertedItem = await client.query(
            `
            INSERT INTO core.purchase_order_items (
                brand_id,
                purchase_order_id,
                variant_id,
                vendor_sku_snapshot,
                line_description,
                qty_ordered,
                qty_received,
                qty_backordered,
                currency,
                unit_cost_cents,
                expected_unit_cost_cents,
                actual_unit_cost_cents,
                allocated_landed_cost_cents
            )
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
            RETURNING id
            `,
            [
              variant.brand_id,
              parentPo.id,
              variant.id,
              item.vendorSkuSnapshot ?? variant.vendor_sku ?? item.sku,
              item.lineDescription,
              item.qtyOrdered,
              childReceivedQty,
              item.qtyBackordered,
              splitPo.currency,
              unitCostCents,
              item.priceExpectedCents,
              actualCost,
              item.allocatedLandedCostCents,
            ]
          );
          parentPoItemId = insertedItem.rows[0].id;
          stats.poItemsInserted += 1;
        }

        if (childReceivedQty > 0) {
          await client.query(
            `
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
            VALUES ($1, $2, $3, $4, $5, $6, NULL, $7, $8, 'import-pos.mjs', $9)
            ON CONFLICT (idempotency_key) DO NOTHING
            `,
            [
              variant.brand_id,
              parentPoItemId,
              shipmentId,
              childReceivedQty,
              unitCostCents + item.allocatedLandedCostCents,
              splitPo.currency,
              `hist-po:${parentPo.po_number}:split:${splitPo.poNumber}:${item.sku}`,
              splitPo.receivedAt,
              `Collapsed from legacy backorder PO ${splitPo.poNumber} (opening stock untouched)`,
            ]
          );
          stats.receiptsInserted += 1;
          stats.historicalUnitsReceived += childReceivedQty;
        }
      }

      // Recompute parent PO completion status & aggregate vendor shipping
      const openItemsRes = await client.query(
        `
        SELECT EXISTS (
            SELECT 1
            FROM core.purchase_order_items
            WHERE purchase_order_id = $1
              AND qty_received < qty_ordered
        ) AS has_open
        `,
        [parentPo.id]
      );
      const newStatus = openItemsRes.rows[0].has_open ? 'partially_received' : 'received';

      await client.query(
        `
        UPDATE core.purchase_orders
        SET status                = $2,
            received_at           = CASE
                                        WHEN $2 = 'received'
                                            THEN GREATEST(COALESCE(received_at, $3::timestamptz), COALESCE($3::timestamptz, received_at))
                                        ELSE received_at
                                    END,
            reconciled_at         = COALESCE($4::timestamptz, reconciled_at),
            vendor_shipping_cents = vendor_shipping_cents + $5,
            updated_at            = NOW()
        WHERE id = $1
        `,
        [
          parentPo.id,
          newStatus,
          splitPo.receivedAt,
          splitPo.reconciledAt,
          splitPo.vendorShippingCents,
        ]
      );

      stats.splitPosCollapsed += 1;
    }

    // -------------------------------------------------------------------------
    // 3. Deposit Rows -> core.po_payments (NEVER core.purchase_orders)
    // -------------------------------------------------------------------------
    for (const dep of depositRows) {
      const vendorId = await upsertSharedVendor(client, dep.vendor, vendorCache);
      stats.vendorsUpserted.add(dep.vendor.code);

      const amountCents = Math.abs(dep.priceChargedCents);
      if (amountCents <= 0) continue;

      // Optional link to a parent PO if boFromPo or poNumber exists in purchase_orders
      let linkedPoId = null;
      const candidatePoNum = dep.boFromPo ?? dep.poNumber;
      const linkedPoRes = await client.query(
        `
        SELECT id
        FROM core.purchase_orders
        WHERE po_number = $1
        ORDER BY (brand_id IS NULL) DESC, created_at ASC
        LIMIT 1
        `,
        [candidatePoNum]
      );
      if (linkedPoRes.rows.length > 0) {
        linkedPoId = linkedPoRes.rows[0].id;
      }

      // Idempotency check for deposit payments
      const existingDep = await client.query(
        `
        SELECT id
        FROM core.po_payments
        WHERE vendor_id = $1
          AND legacy_po_number = $2
          AND payment_type = 'deposit'
          AND amount_cents = $3
          AND COALESCE(description, '') = COALESCE($4, '')
        LIMIT 1
        `,
        [vendorId, dep.poNumber, amountCents, dep.lineDescription]
      );

      if (existingDep.rows.length > 0) {
        stats.depositsSkipped += 1;
        continue;
      }

      await client.query(
        `
        INSERT INTO core.po_payments (
            vendor_id,
            purchase_order_id,
            legacy_po_number,
            payment_type,
            invoice_number,
            currency,
            amount_cents,
            paid_at,
            reconciled_at,
            description,
            notes
        )
        VALUES ($1, $2, $3, 'deposit', $4, $5, $6, $7, $8, $9, $10)
        `,
        [
          vendorId,
          linkedPoId,
          dep.poNumber,
          dep.vendorInvoiceNumber,
          dep.currency,
          amountCents,
          dep.orderedAt,
          dep.reconciledAt,
          dep.lineDescription,
          dep.paymentNotes ?? dep.notes,
        ]
      );

      stats.depositsInserted += 1;
      stats.totalDepositsCents += BigInt(amountCents);
    }

    if (dryRun) {
      await client.query('ROLLBACK');
    } else {
      await client.query('COMMIT');
    }

    // -------------------------------------------------------------------------
    // Summary Report
    // -------------------------------------------------------------------------
    console.log('\n============================================================');
    console.log(
      dryRun
        ? '  PORTFOLIO PO & DEPOSIT IMPORT — DRY RUN (ROLLED BACK)'
        : '  PORTFOLIO PO & DEPOSIT IMPORT — COMMITTED'
    );
    console.log('============================================================');
    console.log(`Source file                 : ${filePath}`);
    console.log(`CSV rows processed          : ${stats.rowsProcessed}`);
    console.log(`Brands ensured              : ${stats.brandsEnsured.join(', ')}`);
    console.log(`Shared vendors upserted     : ${stats.vendorsUpserted.size} (${Array.from(stats.vendorsUpserted).join(', ')})`);
    const stubBreakdown = Object.entries(stats.stubbedByBrand)
      .map(([slug, count]) => `${slug}=${count}`)
      .join(', ');
    console.log(
      `Stubbed SKUs created        : ${stats.stubbedSkus.length}${stubBreakdown ? ` (${stubBreakdown})` : ''}`
    );
    console.log(
      `Historical POs              : ${stats.historicalPosCreated} created, ${stats.historicalPosSkipped} skipped`
    );
    console.log(
      `Collapsed split POs         : ${stats.splitPosCollapsed} collapsed as shipments, ${stats.splitPosSkipped} skipped`
    );
    console.log(`PO line items inserted      : ${stats.poItemsInserted}`);
    console.log(`PO shipments created        : ${stats.shipmentsCreated}`);
    console.log(
      `Historical receipts added   : ${stats.receiptsInserted} (${stats.historicalUnitsReceived} units, live stock untouched)`
    );
    console.log(
      `Deposits -> po_payments     : ${stats.depositsInserted} created (${formatCentsUsd(stats.totalDepositsCents)}), ${stats.depositsSkipped} skipped`
    );
    console.log(
      `Open POs committed          : ${stats.openPosCreated} created (${formatCentsUsd(stats.openPoValueCents)}), ${stats.openPosSkipped} skipped`
    );
    console.log(`Total incoming units added  : ${stats.openPoIncomingUnitsAdded}`);
    console.log(`Dry run                     : ${dryRun ? 'YES (rolled back)' : 'NO (committed)'}`);

    if (stats.warnings.length > 0) {
      console.log(`\nWarnings (${stats.warnings.length}):`);
      for (const w of stats.warnings) {
        console.log(`  - ${w}`);
      }
    }
    console.log('============================================================\n');
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    throw err;
  } finally {
    await client.end();
  }
}

main().catch((err) => {
  console.error(`\n[import:pos] ERROR: ${err.message}`);
  process.exit(1);
});
