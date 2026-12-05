#!/usr/bin/env node
/**
 * Idempotent CLI importer for MitFit baseline catalog, vendors, BOM bundles,
 * and opening warehouse inventory into Commerce Core DB (Supabase PostgreSQL).
 *
 * Usage:
 *   npm run import:catalog -- --file data/imports/mitfit_catalog.csv [--dry-run]
 */

import {
  cleanStr,
  createDbClient,
  ensureMitFitBaseline,
  formatCentsUsd,
  getField,
  hasField,
  loadEnv,
  parseBool,
  parseCliArgs,
  parseIntSafe,
  parseUsdToCents,
  readCsvRows,
} from './lib/import-utils.mjs';

const VALID_VARIANT_TYPES = new Set(['simple', 'component', 'bundle', 'configurable']);
const VALID_PRODUCT_STATUSES = new Set(['draft', 'active', 'archived']);
const USAGE = 'npm run import:catalog -- --file data/imports/mitfit_catalog.csv [--dry-run]';

function parseOptionValues(row, rowNum) {
  const rawJson = getField(row, ['option_values']);
  if (rawJson) {
    try {
      const parsed = JSON.parse(rawJson);
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        return parsed;
      }
      throw new Error('option_values must be a JSON object');
    } catch (err) {
      throw new Error(`Row ${rowNum}: invalid JSON in "option_values": ${err.message}`);
    }
  }

  const options = {};
  const color = getField(row, ['color']);
  const size = getField(row, ['size']);
  const style = getField(row, ['style']);
  if (color) options.color = color;
  if (size) options.size = size;
  if (style) options.style = style;
  return options;
}

function normalizeRow(row) {
  const { rowNum } = row;
  const sku = getField(row, ['sku']);
  if (!sku) {
    throw new Error(`Row ${rowNum}: missing required column "sku".`);
  }

  const rawVariantType = getField(row, ['variant_type', 'AccessAdd']);
  const variantType = rawVariantType ? rawVariantType.toLowerCase() : 'simple';
  if (!VALID_VARIANT_TYPES.has(variantType)) {
    throw new Error(
      `Row ${rowNum} (SKU ${sku}): invalid variant_type "${rawVariantType}". Allowed: simple, component, bundle, configurable.`
    );
  }

  const productCode = getField(row, ['product_code', 'family_code']) ?? sku;
  const handle = getField(row, ['handle']);
  const variantTitle = getField(row, ['variant_title', 'title', 'description']) ?? sku;
  const productTitle = getField(row, ['product_title', 'family_title', 'title']) ?? variantTitle;
  const productType = getField(row, ['product_type', 'category']);

  const rawStatus = getField(row, ['product_status', 'status']);
  const productStatus = rawStatus ? rawStatus.toLowerCase() : 'active';
  if (!VALID_PRODUCT_STATUSES.has(productStatus)) {
    throw new Error(
      `Row ${rowNum} (SKU ${sku}): invalid product status "${rawStatus}". Allowed: draft, active, archived.`
    );
  }

  const modelNumber = getField(row, ['model_number']);
  const barcode = getField(row, ['barcode', 'upc', 'ean']);
  const optionValues = parseOptionValues(row, rowNum);

  const sortOrder = parseIntSafe(getField(row, ['sort_order']), 'sort_order', rowNum, {
    defaultVal: 0,
    min: -32768,
    max: 32767,
  });

  const doNotOrder = parseBool(getField(row, ['do_not_order']), false);

  const weightGrams = parseIntSafe(getField(row, ['weight_grams']), 'weight_grams', rowNum, {
    defaultVal: null,
    min: 0,
  });

  const msrpCents = parseUsdToCents(getField(row, ['msrp_usd', 'retail_price_usd']), 'msrp_usd', rowNum, {
    allowNull: true,
  });

  const vendorUnitCostCents = parseUsdToCents(
    getField(row, ['vendor_unit_cost_usd', 'unit_cost_usd']),
    'vendor_unit_cost_usd',
    rowNum,
    { allowNull: true }
  );

  const landedCogsCents = parseUsdToCents(
    getField(row, ['landed_cogs_usd']),
    'landed_cogs_usd',
    rowNum,
    { allowNull: true }
  );

  // Fall back to vendor_unit_cost_usd when landed_cogs_usd is omitted or blank
  const currentCogsCents = landedCogsCents ?? vendorUnitCostCents ?? 0;

  // Automatically disable inventory tracking for virtual assemblies (bundle / configurable)
  const isVirtualAssembly = variantType === 'bundle' || variantType === 'configurable';
  const trackInventory = isVirtualAssembly
    ? false
    : parseBool(getField(row, ['track_inventory']), true);

  // Vendor & supplier SKU fields (accept vendor_* and vender_* aliases)
  const vendorCode = getField(row, ['vendor_code', 'vender_code']);
  const vendorName = getField(row, ['vendor_name', 'vender_name']);
  const vendorSku = getField(row, ['vendor_sku', 'vender_sku']) ?? sku;
  const leadTimeDays = parseIntSafe(getField(row, ['lead_time_days']), 'lead_time_days', rowNum, {
    defaultVal: null,
    min: 0,
  });
  const targetCoverDays = parseIntSafe(
    getField(row, ['target_cover_days']),
    'target_cover_days',
    rowNum,
    { defaultVal: 30, min: 1 }
  );
  const moq = parseIntSafe(getField(row, ['moq']), 'moq', rowNum, { defaultVal: 0, min: 0 });
  const casePackQty = parseIntSafe(getField(row, ['case_pack_qty']), 'case_pack_qty', rowNum, {
    defaultVal: 0,
    min: 0,
  });

  // Warehouse opening inventory fields
  const warehouseOnHand = parseIntSafe(
    getField(row, ['warehouse_on_hand', 'on_hand']),
    'warehouse_on_hand',
    rowNum,
    { defaultVal: 0, min: 0 }
  );
  const binLocation = getField(row, ['bin_location']);
  const reorderPoint = parseIntSafe(getField(row, ['reorder_point']), 'reorder_point', rowNum, {
    defaultVal: 0,
    min: 0,
  });
  const hasSafetyStock = hasField(row, ['safety_stock']) && getField(row, ['safety_stock']) !== null;
  const safetyStock = parseIntSafe(getField(row, ['safety_stock']), 'safety_stock', rowNum, {
    defaultVal: 0,
    min: 0,
  });

  const bundleComponents = getField(row, ['bundle_components']);

  return {
    rowNum,
    sku,
    variantType,
    productCode,
    handle,
    productTitle,
    productType,
    productStatus,
    variantTitle,
    modelNumber,
    barcode,
    optionValues,
    sortOrder,
    doNotOrder,
    weightGrams,
    msrpCents,
    currentCogsCents,
    trackInventory,
    vendorCode,
    vendorName,
    vendorSku,
    vendorUnitCostCents: vendorUnitCostCents ?? currentCogsCents,
    leadTimeDays,
    targetCoverDays,
    moq,
    casePackQty,
    warehouseOnHand,
    binLocation,
    reorderPoint,
    hasSafetyStock,
    safetyStock,
    bundleComponents,
  };
}

function parseBundleComponentsSpec(spec, rowNum, parentSku) {
  const entries = spec
    .split('|')
    .map((part) => part.trim())
    .filter(Boolean);

  return entries.map((entry, idx) => {
    const [rawSku, rawQty] = entry.split(':').map((s) => s.trim());
    const componentSku = cleanStr(rawSku);
    if (!componentSku) {
      throw new Error(
        `Row ${rowNum} (SKU ${parentSku}): malformed bundle_components entry "${entry}".`
      );
    }
    const qty = rawQty ? parseIntSafe(rawQty, 'bundle_components qty', rowNum, { min: 1 }) : 1;
    return {
      componentSku,
      quantityRequired: qty,
      sortOrder: idx + 1,
    };
  });
}

async function main() {
  loadEnv();
  const { filePath, dryRun } = parseCliArgs(process.argv.slice(2), USAGE);
  const rawRows = readCsvRows(filePath);

  if (rawRows.length === 0) {
    console.log(`No data rows found in ${filePath}. Nothing to import.`);
    return;
  }

  // Validate and normalize every row before opening a DB transaction
  const parsedRows = rawRows.map(normalizeRow);

  const client = await createDbClient();
  const stats = {
    rowsProcessed: parsedRows.length,
    productsUpserted: new Set(),
    variantsUpserted: 0,
    variantTypes: { simple: 0, component: 0, bundle: 0, configurable: 0 },
    vendorsUpserted: new Set(),
    vendorSkusUpserted: 0,
    bomLinksUpserted: 0,
    inventoryLevelsUpserted: 0,
    bundleLegacyBinsStored: 0,
    ledgerApplied: 0,
    ledgerSkipped: 0,
    totalOpeningUnitsApplied: 0,
    totalOpeningUnitsCsv: 0,
    totalOpeningValueCents: 0n,
    warnings: [],
  };

  try {
    await client.query('BEGIN');

    const { brandId, mainWarehouseId } = await ensureMitFitBaseline(client);

    const productCodeToId = new Map();
    const vendorCodeToId = new Map();
    const skuToVariantId = new Map();

    // Pre-load existing brand variants so BOM resolution works on incremental CSV imports too
    const existingVariantsRes = await client.query(
      `SELECT id, sku FROM core.product_variants WHERE brand_id = $1`,
      [brandId]
    );
    for (const v of existingVariantsRes.rows) {
      skuToVariantId.set(v.sku, v.id);
    }

    // -------------------------------------------------------------------------
    // Pass 1: Upsert products, variants, vendors, vendor_skus, & opening stock
    // -------------------------------------------------------------------------
    for (const item of parsedRows) {
      // 1a. Upsert core.products keyed on (brand_id, product_code) with nullable handle
      let productId = productCodeToId.get(item.productCode);
      if (!productId) {
        const prodRes = await client.query(
          `
          INSERT INTO core.products (
              brand_id, product_code, handle, title, product_type, status
          )
          VALUES ($1, $2, $3, $4, $5, $6)
          ON CONFLICT (brand_id, product_code) WHERE product_code IS NOT NULL
          DO UPDATE SET
              handle       = COALESCE(EXCLUDED.handle, core.products.handle),
              title        = EXCLUDED.title,
              product_type = COALESCE(EXCLUDED.product_type, core.products.product_type),
              status       = EXCLUDED.status,
              updated_at   = NOW()
          RETURNING id
          `,
          [
            brandId,
            item.productCode,
            item.handle,
            item.productTitle,
            item.productType,
            item.productStatus,
          ]
        );
        productId = prodRes.rows[0].id;
        productCodeToId.set(item.productCode, productId);
        stats.productsUpserted.add(item.productCode);
      }

      // 1b. Upsert core.product_variants keyed on (brand_id, sku)
      // For non-tracked bundles/configurable items, preserve bin_location in metadata
      const variantMetadata =
        !item.trackInventory && item.binLocation
          ? { legacy_bin_location: item.binLocation }
          : {};

      const varRes = await client.query(
        `
        INSERT INTO core.product_variants (
            brand_id,
            product_id,
            sku,
            model_number,
            barcode,
            title,
            option_values,
            variant_type,
            sort_order,
            do_not_order,
            currency,
            msrp_cents,
            current_cogs_cents,
            weight_grams,
            track_inventory,
            is_active,
            metadata
        )
        VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, $8, $9, $10, 'USD', $11, $12, $13, $14, TRUE, $15::jsonb)
        ON CONFLICT (brand_id, sku) DO UPDATE
        SET product_id         = EXCLUDED.product_id,
            model_number       = COALESCE(EXCLUDED.model_number, core.product_variants.model_number),
            barcode            = COALESCE(EXCLUDED.barcode, core.product_variants.barcode),
            title              = EXCLUDED.title,
            option_values      = CASE
                                     WHEN EXCLUDED.option_values = '{}'::jsonb
                                         THEN core.product_variants.option_values
                                     ELSE EXCLUDED.option_values
                                 END,
            variant_type       = EXCLUDED.variant_type,
            sort_order         = EXCLUDED.sort_order,
            do_not_order       = EXCLUDED.do_not_order,
            msrp_cents         = COALESCE(EXCLUDED.msrp_cents, core.product_variants.msrp_cents),
            current_cogs_cents = EXCLUDED.current_cogs_cents,
            weight_grams       = COALESCE(EXCLUDED.weight_grams, core.product_variants.weight_grams),
            track_inventory    = EXCLUDED.track_inventory,
            metadata           = core.product_variants.metadata || EXCLUDED.metadata,
            updated_at         = NOW()
        RETURNING id
        `,
        [
          brandId,
          productId,
          item.sku,
          item.modelNumber,
          item.barcode,
          item.variantTitle,
          JSON.stringify(item.optionValues),
          item.variantType,
          item.sortOrder,
          item.doNotOrder,
          item.msrpCents,
          item.currentCogsCents,
          item.weightGrams,
          item.trackInventory,
          JSON.stringify(variantMetadata),
        ]
      );
      const variantId = varRes.rows[0].id;
      skuToVariantId.set(item.sku, variantId);
      stats.variantsUpserted += 1;
      stats.variantTypes[item.variantType] += 1;

      if (!item.trackInventory && item.binLocation) {
        stats.bundleLegacyBinsStored += 1;
      }

      // 1c. Upsert core.vendors (reuse portfolio-shared vendor if code exists with brand_id IS NULL)
      let vendorId = null;
      if (item.vendorCode) {
        vendorId = vendorCodeToId.get(item.vendorCode);
        if (!vendorId) {
          const existingVendor = await client.query(
            `
            SELECT id
            FROM core.vendors
            WHERE code = $1
              AND (brand_id IS NULL OR brand_id = $2)
            ORDER BY (brand_id IS NULL) DESC, created_at ASC
            LIMIT 1
            `,
            [item.vendorCode, brandId]
          );

          if (existingVendor.rows.length > 0) {
            vendorId = existingVendor.rows[0].id;
            if (item.vendorName && item.vendorName !== item.vendorCode) {
              await client.query(
                `
                UPDATE core.vendors
                SET name       = $2,
                    updated_at = NOW()
                WHERE id = $1
                `,
                [vendorId, item.vendorName]
              );
            }
          } else {
            const vendRes = await client.query(
              `
              INSERT INTO core.vendors (
                  brand_id, code, name, default_lead_time_days, currency, is_active
              )
              VALUES ($1, $2, $3, $4, 'USD', TRUE)
              ON CONFLICT (brand_id, code) DO UPDATE
              SET name       = CASE
                                   WHEN EXCLUDED.name <> EXCLUDED.code THEN EXCLUDED.name
                                   ELSE core.vendors.name
                               END,
                  updated_at = NOW()
              RETURNING id
              `,
              [
                brandId,
                item.vendorCode,
                item.vendorName ?? item.vendorCode,
                item.leadTimeDays ?? 30,
              ]
            );
            vendorId = vendRes.rows[0].id;
          }
          vendorCodeToId.set(item.vendorCode, vendorId);
          stats.vendorsUpserted.add(item.vendorCode);
        }

        // 1d. Upsert core.vendor_skus ONLY for non-bundle variants with moq > 0 and case_pack_qty > 0
        if (item.variantType !== 'bundle' && item.moq > 0 && item.casePackQty > 0) {
          // Ensure partial unique index idx_vendor_skus_one_preferred_per_variant is respected on vendor changes
          await client.query(
            `
            UPDATE core.vendor_skus
            SET is_preferred = FALSE,
                updated_at   = NOW()
            WHERE variant_id   = $1
              AND vendor_id   <> $2
              AND is_preferred = TRUE
            `,
            [variantId, vendorId]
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
                lead_time_days,
                target_cover_days,
                is_preferred
            )
            VALUES ($1, $2, $3, $4, 'USD', $5, $6, $7, $8, $9, TRUE)
            ON CONFLICT (vendor_id, variant_id) DO UPDATE
            SET vendor_sku        = EXCLUDED.vendor_sku,
                unit_cost_cents   = EXCLUDED.unit_cost_cents,
                moq               = EXCLUDED.moq,
                case_pack_qty     = EXCLUDED.case_pack_qty,
                lead_time_days    = COALESCE(EXCLUDED.lead_time_days, core.vendor_skus.lead_time_days),
                target_cover_days = EXCLUDED.target_cover_days,
                is_preferred      = TRUE,
                updated_at        = NOW()
            `,
            [
              brandId,
              vendorId,
              variantId,
              item.vendorSku,
              item.vendorUnitCostCents,
              item.moq,
              item.casePackQty,
              item.leadTimeDays,
              item.targetCoverDays,
            ]
          );
          stats.vendorSkusUpserted += 1;
        }
      }

      // 1e. Opening inventory for physical (track_inventory = TRUE) variants ONLY
      if (item.trackInventory) {
        stats.totalOpeningUnitsCsv += item.warehouseOnHand;

        if (item.warehouseOnHand > 0) {
          const idempotencyKey = `opening:mitfit:MAIN-WH:${item.sku}`;
          const moveRes = await client.query(
            `
            SELECT ledger_id, applied, new_on_hand, new_available
            FROM core.record_inventory_movement(
                p_brand_id        => $1,
                p_variant_id      => $2,
                p_location_id     => $3,
                p_quantity_delta  => $4,
                p_reason          => 'cycle_count',
                p_idempotency_key => $5,
                p_unit_cost_cents => $6,
                p_currency        => 'USD',
                p_notes           => 'Baseline opening inventory import',
                p_created_by      => 'import-catalog.mjs'
            )
            `,
            [
              brandId,
              variantId,
              mainWarehouseId,
              item.warehouseOnHand,
              idempotencyKey,
              item.currentCogsCents,
            ]
          );

          const applied = moveRes.rows[0]?.applied === true;
          if (applied) {
            stats.ledgerApplied += 1;
            stats.totalOpeningUnitsApplied += item.warehouseOnHand;
            stats.totalOpeningValueCents +=
              BigInt(item.warehouseOnHand) * BigInt(item.currentCogsCents);
          } else {
            stats.ledgerSkipped += 1;
          }
        }

        // Always upsert inventory_levels so bin_location and reorder_point are saved
        // even for 0-stock SKUs, without overwriting on_hand.
        await client.query(
          `
          INSERT INTO core.inventory_levels (
              variant_id,
              location_id,
              brand_id,
              on_hand,
              bin_location,
              reorder_point,
              safety_stock,
              updated_at
          )
          VALUES ($1, $2, $3, 0, $4, $5, $6, NOW())
          ON CONFLICT (variant_id, location_id) DO UPDATE
          SET bin_location  = COALESCE(EXCLUDED.bin_location, core.inventory_levels.bin_location),
              reorder_point = EXCLUDED.reorder_point,
              safety_stock  = CASE
                                  WHEN $7 THEN EXCLUDED.safety_stock
                                  ELSE core.inventory_levels.safety_stock
                              END,
              updated_at    = NOW()
          `,
          [
            variantId,
            mainWarehouseId,
            brandId,
            item.binLocation,
            item.reorderPoint,
            item.safetyStock,
            item.hasSafetyStock,
          ]
        );
        stats.inventoryLevelsUpserted += 1;
      }
    }

    // -------------------------------------------------------------------------
    // Pass 2: BOM wiring after all variants are upserted
    // -------------------------------------------------------------------------
    // Build a case-insensitive SKU lookup fallback for sibling matching
    const upperSkuToId = new Map();
    for (const [k, v] of skuToVariantId.entries()) {
      upperSkuToId.set(k.toUpperCase(), v);
    }

    const resolveSkuId = (targetSku) =>
      skuToVariantId.get(targetSku) ?? upperSkuToId.get(targetSku.toUpperCase()) ?? null;

    for (const item of parsedRows) {
      const parentVariantId = skuToVariantId.get(item.sku);
      let componentsToLink = [];

      if (item.bundleComponents) {
        componentsToLink = parseBundleComponentsSpec(item.bundleComponents, item.rowNum, item.sku);
      } else if (item.variantType === 'bundle' && /-00135$/i.test(item.sku)) {
        const prefix = item.sku.replace(/-00135$/i, '');
        const siblingSuffixes = ['-01', '-03', '-05'];
        const foundSiblings = [];
        const missingSiblings = [];

        siblingSuffixes.forEach((suffix, idx) => {
          const siblingSku = `${prefix}${suffix}`;
          if (resolveSkuId(siblingSku)) {
            foundSiblings.push({
              componentSku: siblingSku,
              quantityRequired: 1,
              sortOrder: idx + 1,
            });
          } else {
            missingSiblings.push(siblingSku);
          }
        });

        componentsToLink = foundSiblings;
        if (missingSiblings.length > 0) {
          stats.warnings.push(
            `Bundle ${item.sku}: linked ${foundSiblings.length}/3 siblings; missing: ${missingSiblings.join(', ')}`
          );
        }
      }

      for (const comp of componentsToLink) {
        const componentVariantId = resolveSkuId(comp.componentSku);
        if (!componentVariantId) {
          stats.warnings.push(
            `Row ${item.rowNum} (Bundle ${item.sku}): component SKU "${comp.componentSku}" not found in brand catalog; skipped.`
          );
          continue;
        }
        if (componentVariantId === parentVariantId) {
          stats.warnings.push(
            `Row ${item.rowNum} (Bundle ${item.sku}): skipping self-referencing BOM component "${comp.componentSku}".`
          );
          continue;
        }

        await client.query(
          `
          INSERT INTO core.bom_components (
              brand_id,
              parent_variant_id,
              component_variant_id,
              quantity_required,
              sort_order
          )
          VALUES ($1, $2, $3, $4, $5)
          ON CONFLICT (parent_variant_id, component_variant_id) DO UPDATE
          SET quantity_required = EXCLUDED.quantity_required,
              sort_order        = EXCLUDED.sort_order,
              updated_at        = NOW()
          `,
          [brandId, parentVariantId, componentVariantId, comp.quantityRequired, comp.sortOrder]
        );
        stats.bomLinksUpserted += 1;
      }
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
        ? '  MITFIT CATALOG IMPORT — DRY RUN (TRANSACTION ROLLED BACK)'
        : '  MITFIT CATALOG IMPORT — COMMITTED'
    );
    console.log('============================================================');
    console.log(`Source file               : ${filePath}`);
    console.log(`CSV rows processed        : ${stats.rowsProcessed}`);
    console.log(`Products upserted         : ${stats.productsUpserted.size}`);
    console.log(
      `Variants upserted         : ${stats.variantsUpserted} (simple=${stats.variantTypes.simple}, component=${stats.variantTypes.component}, bundle=${stats.variantTypes.bundle}, configurable=${stats.variantTypes.configurable})`
    );
    console.log(`BOM component links       : ${stats.bomLinksUpserted}`);
    console.log(`Vendors upserted          : ${stats.vendorsUpserted.size}`);
    console.log(`Vendor SKUs upserted      : ${stats.vendorSkusUpserted}`);
    console.log(`Inventory levels upserted : ${stats.inventoryLevelsUpserted}`);
    if (stats.bundleLegacyBinsStored > 0) {
      console.log(`Bundle legacy bins saved  : ${stats.bundleLegacyBinsStored} (stored in variant metadata)`);
    }
    console.log(`Ledger movements applied  : ${stats.ledgerApplied}`);
    console.log(`Ledger movements skipped  : ${stats.ledgerSkipped} (already idempotent)`);
    console.log(
      `Total opening units       : ${stats.totalOpeningUnitsApplied} applied (${stats.totalOpeningUnitsCsv} in CSV)`
    );
    console.log(`Opening inventory value   : ${formatCentsUsd(stats.totalOpeningValueCents)} (applied)`);
    console.log(`Dry run                   : ${dryRun ? 'YES (rolled back)' : 'NO (committed)'}`);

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
  console.error(`\n[import:catalog] ERROR: ${err.message}`);
  process.exit(1);
});
