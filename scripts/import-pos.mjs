#!/usr/bin/env node
/**
 * Idempotent CLI importer for MitFit open purchase orders into Commerce Core DB.
 *
 * Groups CSV rows by po_number. For each new po_number:
 *   1. Inserts core.purchase_orders with status = 'draft'
 *   2. Inserts all core.purchase_order_items
 *   3. Updates core.purchase_orders.subtotal_cents
 *   4. Transitions status to target status ('submitted' or 'in_transit') so
 *      trg_purchase_orders_sync_incoming increments core.inventory_levels.incoming.
 * Existing po_number rows are skipped idempotently.
 *
 * Usage:
 *   npm run import:pos -- --file data/imports/mitfit_open_pos.csv [--dry-run]
 */

import {
  createDbClient,
  ensureMitFitBaseline,
  formatCentsUsd,
  getField,
  loadEnv,
  parseCliArgs,
  parseIntSafe,
  parseTimestamp,
  parseUsdToCents,
  readCsvRows,
} from './lib/import-utils.mjs';

const ALLOWED_TARGET_STATUSES = new Set(['draft', 'submitted', 'in_transit']);
const USAGE = 'npm run import:pos -- --file data/imports/mitfit_open_pos.csv [--dry-run]';

function normalizeStatus(rawStatus, rowNum, poNumber) {
  if (!rawStatus) return 'submitted';
  const norm = rawStatus.trim().toLowerCase().replace(/[\s-]+/g, '_');
  if (!ALLOWED_TARGET_STATUSES.has(norm)) {
    throw new Error(
      `Row ${rowNum} (PO ${poNumber}): unsupported status "${rawStatus}". Allowed for open PO import: draft, submitted, in_transit.`
    );
  }
  return norm;
}

function normalizeRow(row) {
  const { rowNum } = row;
  const poNumber = getField(row, ['po_number', 'po_num', 'po']);
  if (!poNumber) {
    throw new Error(`Row ${rowNum}: missing required column "po_number".`);
  }

  const vendorCode = getField(row, ['vendor_code', 'vender_code']);
  if (!vendorCode) {
    throw new Error(`Row ${rowNum} (PO ${poNumber}): missing required column "vendor_code".`);
  }
  const vendorName = getField(row, ['vendor_name', 'vender_name']);

  const sku = getField(row, ['sku']);
  if (!sku) {
    throw new Error(`Row ${rowNum} (PO ${poNumber}): missing required column "sku".`);
  }

  const qtyOrdered = parseIntSafe(
    getField(row, ['qty_ordered', 'quantity', 'qty']),
    'qty_ordered',
    rowNum,
    { min: 1 }
  );
  if (qtyOrdered === null) {
    throw new Error(`Row ${rowNum} (PO ${poNumber}, SKU ${sku}): missing required "qty_ordered".`);
  }

  const qtyReceived = parseIntSafe(getField(row, ['qty_received']), 'qty_received', rowNum, {
    defaultVal: 0,
    min: 0,
    max: qtyOrdered,
  });

  const unitCostCents = parseUsdToCents(
    getField(row, ['unit_cost_usd', 'vendor_unit_cost_usd']),
    'unit_cost_usd',
    rowNum,
    { allowNull: true }
  );

  const allocatedLandedCostCents = parseUsdToCents(
    getField(row, ['allocated_landed_cost_usd']),
    'allocated_landed_cost_usd',
    rowNum,
    { defaultVal: 0 }
  );

  const destinationLocationCode =
    getField(row, ['destination_location_code', 'location_code']) ?? 'MAIN-WH';

  const status = normalizeStatus(getField(row, ['status', 'po_status']), rowNum, poNumber);
  const currency = (getField(row, ['currency']) ?? 'USD').toUpperCase();
  if (currency.length !== 3) {
    throw new Error(`Row ${rowNum} (PO ${poNumber}): currency "${currency}" must be a 3-letter ISO-4217 code.`);
  }

  const orderedAt = parseTimestamp(
    getField(row, ['ordered_at', 'order_date']),
    'ordered_at',
    rowNum
  );
  const expectedAt = parseTimestamp(
    getField(row, ['expected_at', 'expected_date', 'eta']),
    'expected_at',
    rowNum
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

  const vendorSkuSnapshot = getField(row, ['vendor_sku', 'vendor_sku_snapshot', 'vender_sku']);
  const notes = getField(row, ['notes', 'po_notes']);

  return {
    rowNum,
    poNumber,
    vendorCode,
    vendorName,
    destinationLocationCode,
    status,
    currency,
    orderedAt,
    expectedAt,
    freightCents,
    dutiesTariffsCents,
    otherFeesCents,
    notes,
    sku,
    vendorSkuSnapshot,
    qtyOrdered,
    qtyReceived,
    unitCostCents,
    allocatedLandedCostCents,
  };
}

function groupRowsByPo(rows) {
  const groups = new Map();

  for (const row of rows) {
    if (!groups.has(row.poNumber)) {
      groups.set(row.poNumber, {
        poNumber: row.poNumber,
        vendorCode: row.vendorCode,
        vendorName: row.vendorName,
        destinationLocationCode: row.destinationLocationCode,
        status: row.status,
        currency: row.currency,
        orderedAt: row.orderedAt,
        expectedAt: row.expectedAt,
        freightCents: row.freightCents,
        dutiesTariffsCents: row.dutiesTariffsCents,
        otherFeesCents: row.otherFeesCents,
        notes: row.notes,
        items: [],
        seenSkus: new Set(),
      });
    }

    const group = groups.get(row.poNumber);

    if (group.vendorCode !== row.vendorCode) {
      throw new Error(
        `Row ${row.rowNum} (PO ${row.poNumber}): conflicting vendor_code "${row.vendorCode}" vs "${group.vendorCode}".`
      );
    }
    if (group.destinationLocationCode !== row.destinationLocationCode) {
      throw new Error(
        `Row ${row.rowNum} (PO ${row.poNumber}): conflicting destination location "${row.destinationLocationCode}" vs "${group.destinationLocationCode}".`
      );
    }
    if (group.status !== row.status) {
      throw new Error(
        `Row ${row.rowNum} (PO ${row.poNumber}): conflicting status "${row.status}" vs "${group.status}".`
      );
    }
    if (group.seenSkus.has(row.sku)) {
      throw new Error(
        `Row ${row.rowNum} (PO ${row.poNumber}): duplicate SKU "${row.sku}" in the same purchase order.`
      );
    }

    // Preserve first non-null header metadata across lines in the same PO
    if (!group.vendorName && row.vendorName) group.vendorName = row.vendorName;
    if (!group.orderedAt && row.orderedAt) group.orderedAt = row.orderedAt;
    if (!group.expectedAt && row.expectedAt) group.expectedAt = row.expectedAt;
    if (!group.notes && row.notes) group.notes = row.notes;
    if (group.freightCents === 0 && row.freightCents > 0) group.freightCents = row.freightCents;
    if (group.dutiesTariffsCents === 0 && row.dutiesTariffsCents > 0) {
      group.dutiesTariffsCents = row.dutiesTariffsCents;
    }
    if (group.otherFeesCents === 0 && row.otherFeesCents > 0) {
      group.otherFeesCents = row.otherFeesCents;
    }

    group.seenSkus.add(row.sku);
    group.items.push(row);
  }

  return Array.from(groups.values());
}

async function main() {
  loadEnv();
  const { filePath, dryRun } = parseCliArgs(process.argv.slice(2), USAGE);
  const rawRows = readCsvRows(filePath);

  if (rawRows.length === 0) {
    console.log(`No data rows found in ${filePath}. Nothing to import.`);
    return;
  }

  const parsedRows = rawRows.map(normalizeRow);
  const poGroups = groupRowsByPo(parsedRows);

  const client = await createDbClient();
  const stats = {
    rowsProcessed: parsedRows.length,
    posInCsv: poGroups.length,
    posCreated: 0,
    posSkipped: 0,
    poItemsInserted: 0,
    incomingUnitsAdded: 0,
    totalPoValueCents: 0n,
    skippedPoNumbers: [],
  };

  try {
    await client.query('BEGIN');

    const { brandId } = await ensureMitFitBaseline(client);

    for (const po of poGroups) {
      // Idempotency check: skip existing po_number cleanly
      const existingPo = await client.query(
        `
        SELECT id, status
        FROM core.purchase_orders
        WHERE brand_id = $1 AND po_number = $2
        `,
        [brandId, po.poNumber]
      );

      if (existingPo.rows.length > 0) {
        stats.posSkipped += 1;
        stats.skippedPoNumbers.push(po.poNumber);
        continue;
      }

      // Resolve vendor (lookup existing or upsert if vendor_name is provided)
      let vendorRes = await client.query(
        `SELECT id FROM core.vendors WHERE brand_id = $1 AND code = $2`,
        [brandId, po.vendorCode]
      );
      let vendorId;
      if (vendorRes.rows.length > 0) {
        vendorId = vendorRes.rows[0].id;
      } else {
        vendorRes = await client.query(
          `
          INSERT INTO core.vendors (brand_id, code, name, currency, is_active)
          VALUES ($1, $2, $3, $4, TRUE)
          RETURNING id
          `,
          [brandId, po.vendorCode, po.vendorName ?? po.vendorCode, po.currency]
        );
        vendorId = vendorRes.rows[0].id;
      }

      // Resolve destination location
      const locRes = await client.query(
        `SELECT id FROM core.locations WHERE brand_id = $1 AND code = $2`,
        [brandId, po.destinationLocationCode]
      );
      if (locRes.rows.length === 0) {
        throw new Error(
          `PO ${po.poNumber}: destination location "${po.destinationLocationCode}" not found for brand mitfit.`
        );
      }
      const destinationLocationId = locRes.rows[0].id;

      // 1. Insert purchase order as 'draft' first so items are in place before trigger fires
      const poInsertRes = await client.query(
        `
        INSERT INTO core.purchase_orders (
            brand_id,
            po_number,
            vendor_id,
            destination_location_id,
            status,
            currency,
            ordered_at,
            expected_at,
            subtotal_cents,
            freight_cents,
            duties_tariffs_cents,
            other_fees_cents,
            notes,
            created_by
        )
        VALUES ($1, $2, $3, $4, 'draft', $5, $6, $7, 0, $8, $9, $10, $11, 'import-pos.mjs')
        RETURNING id
        `,
        [
          brandId,
          po.poNumber,
          vendorId,
          destinationLocationId,
          po.currency,
          po.orderedAt,
          po.expectedAt,
          po.freightCents,
          po.dutiesTariffsCents,
          po.otherFeesCents,
          po.notes,
        ]
      );
      const purchaseOrderId = poInsertRes.rows[0].id;

      // 2. Insert all purchase order items & accumulate exact BigInt subtotal_cents
      let subtotalCents = 0n;
      let poOpenUnits = 0;

      for (const item of po.items) {
        const varRes = await client.query(
          `
          SELECT
              pv.id,
              pv.sku,
              pv.current_cogs_cents,
              vs.vendor_sku,
              vs.unit_cost_cents AS vendor_sku_unit_cost_cents
          FROM core.product_variants pv
          LEFT JOIN core.vendor_skus vs
            ON vs.variant_id = pv.id
           AND vs.vendor_id = $3
          WHERE pv.brand_id = $1
            AND pv.sku = $2
          `,
          [brandId, item.sku, vendorId]
        );

        if (varRes.rows.length === 0) {
          throw new Error(
            `Row ${item.rowNum} (PO ${po.poNumber}): SKU "${item.sku}" not found in core.product_variants. Run import:catalog first.`
          );
        }

        const variant = varRes.rows[0];
        const resolvedUnitCostCents =
          item.unitCostCents ??
          (variant.vendor_sku_unit_cost_cents !== null
            ? Number(variant.vendor_sku_unit_cost_cents)
            : Number(variant.current_cogs_cents));

        const resolvedVendorSku = item.vendorSkuSnapshot ?? variant.vendor_sku ?? item.sku;

        await client.query(
          `
          INSERT INTO core.purchase_order_items (
              brand_id,
              purchase_order_id,
              variant_id,
              vendor_sku_snapshot,
              qty_ordered,
              qty_received,
              currency,
              unit_cost_cents,
              allocated_landed_cost_cents
          )
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
          `,
          [
            brandId,
            purchaseOrderId,
            variant.id,
            resolvedVendorSku,
            item.qtyOrdered,
            item.qtyReceived,
            po.currency,
            resolvedUnitCostCents,
            item.allocatedLandedCostCents,
          ]
        );

        subtotalCents += BigInt(item.qtyOrdered) * BigInt(resolvedUnitCostCents);
        poOpenUnits += item.qtyOrdered - item.qtyReceived;
        stats.poItemsInserted += 1;
      }

      // 3. Update subtotal_cents on the draft PO
      await client.query(
        `
        UPDATE core.purchase_orders
        SET subtotal_cents = $1,
            updated_at     = NOW()
        WHERE id = $2
        `,
        [subtotalCents.toString(), purchaseOrderId]
      );

      // 4. Transition status from 'draft' -> target ('submitted' or 'in_transit')
      //    so trg_purchase_orders_sync_incoming updates core.inventory_levels.incoming
      if (po.status !== 'draft') {
        await client.query(
          `
          UPDATE core.purchase_orders
          SET status     = $1,
              updated_at = NOW()
          WHERE id = $2
          `,
          [po.status, purchaseOrderId]
        );
        stats.incomingUnitsAdded += poOpenUnits;
      }

      stats.posCreated += 1;
      stats.totalPoValueCents +=
        subtotalCents +
        BigInt(po.freightCents) +
        BigInt(po.dutiesTariffsCents) +
        BigInt(po.otherFeesCents);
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
        ? '  MITFIT OPEN PO IMPORT — DRY RUN (TRANSACTION ROLLED BACK)'
        : '  MITFIT OPEN PO IMPORT — COMMITTED'
    );
    console.log('============================================================');
    console.log(`Source file          : ${filePath}`);
    console.log(`CSV rows processed   : ${stats.rowsProcessed}`);
    console.log(`POs in CSV           : ${stats.posInCsv}`);
    console.log(`POs created          : ${stats.posCreated}`);
    console.log(`POs skipped          : ${stats.posSkipped} (already exist)`);
    console.log(`PO line items added  : ${stats.poItemsInserted}`);
    console.log(`Incoming units added : ${stats.incomingUnitsAdded}`);
    console.log(`Total new PO value   : ${formatCentsUsd(stats.totalPoValueCents)}`);
    console.log(`Dry run              : ${dryRun ? 'YES (rolled back)' : 'NO (committed)'}`);

    if (stats.skippedPoNumbers.length > 0) {
      console.log(`Skipped PO numbers   : ${stats.skippedPoNumbers.join(', ')}`);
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
