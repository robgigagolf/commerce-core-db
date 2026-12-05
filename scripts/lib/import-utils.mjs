import fs from 'node:fs';
import path from 'node:path';
import dotenv from 'dotenv';
import pg from 'pg';
import { parse } from 'csv-parse/sync';

const { Client } = pg;

/**
 * Load environment variables from .env.local (if present) and .env.
 */
export function loadEnv() {
  const cwd = process.cwd();
  const envLocal = path.resolve(cwd, '.env.local');
  const envDefault = path.resolve(cwd, '.env');
  if (fs.existsSync(envLocal)) {
    dotenv.config({ path: envLocal });
  }
  if (fs.existsSync(envDefault)) {
    dotenv.config({ path: envDefault });
  }
}

/**
 * Parse CLI arguments supporting:
 *   --file <path> | --file=<path>
 *   --dry-run
 *   --help | -h
 */
export function parseCliArgs(argv, usageLine) {
  let filePath = null;
  let dryRun = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--help' || arg === '-h') {
      console.log(`Usage: ${usageLine}`);
      process.exit(0);
    } else if (arg === '--dry-run') {
      dryRun = true;
    } else if (arg === '--file') {
      filePath = argv[i + 1] ?? null;
      i += 1;
    } else if (arg.startsWith('--file=')) {
      filePath = arg.slice('--file='.length);
    } else {
      throw new Error(`Unknown argument "${arg}". Usage: ${usageLine}`);
    }
  }

  if (!filePath) {
    throw new Error(`Missing required --file argument. Usage: ${usageLine}`);
  }

  const resolvedPath = path.resolve(process.cwd(), filePath);
  if (!fs.existsSync(resolvedPath)) {
    throw new Error(`CSV file not found: ${resolvedPath}`);
  }

  return { filePath: resolvedPath, dryRun };
}

/**
 * Create a connected PostgreSQL client using DATABASE_URL.
 * Uses SSL { rejectUnauthorized: false } for Supabase Session Pooler URIs.
 */
export async function createDbClient() {
  const connectionString = process.env.DATABASE_URL?.trim();
  if (!connectionString) {
    throw new Error(
      'DATABASE_URL is not set. Copy .env.example to .env and configure your Supabase Session Pooler URI.'
    );
  }

  const isLocalDisableSsl =
    /sslmode=disable/i.test(connectionString) ||
    /^postgres(ql)?:\/\/[^/]*@(localhost|127\.0\.0\.1)(:|\/)/i.test(connectionString);

  const client = new Client({
    connectionString,
    ssl: isLocalDisableSsl ? false : { rejectUnauthorized: false },
  });

  await client.connect();
  return client;
}

/**
 * Read and parse a CSV file with UTF-8 BOM stripping and header normalization.
 * Returns array of objects with original keys plus a lowercase lookup map helper.
 */
export function readCsvRows(filePath) {
  const raw = fs.readFileSync(filePath, 'utf8');
  const records = parse(raw, {
    columns: (headers) => headers.map((h) => String(h ?? '').trim()),
    bom: true,
    trim: true,
    skip_empty_lines: true,
    relax_quotes: true,
  });

  return records.map((record, idx) => {
    const normalized = new Map();
    for (const [key, val] of Object.entries(record)) {
      const normKey = key.trim().toLowerCase();
      if (!normalized.has(normKey)) {
        normalized.set(normKey, val);
      }
    }
    return {
      rowNum: idx + 2, // 1-based header row + data offset
      raw: record,
      normalized,
    };
  });
}

/**
 * Fetch the first non-undefined field value matching any alias (case-insensitive).
 */
export function getField(row, aliases) {
  for (const alias of aliases) {
    const key = alias.trim().toLowerCase();
    if (row.normalized.has(key)) {
      const val = row.normalized.get(key);
      if (val !== undefined && val !== null && String(val).trim() !== '') {
        return String(val).trim();
      }
    }
  }
  return null;
}

/**
 * Check whether any of the given column aliases exist in the CSV header (even if blank on this row).
 */
export function hasField(row, aliases) {
  return aliases.some((alias) => row.normalized.has(alias.trim().toLowerCase()));
}

/**
 * Clean a string value; returns null if empty.
 */
export function cleanStr(val) {
  if (val === undefined || val === null) return null;
  const s = String(val).trim();
  return s === '' ? null : s;
}

/**
 * Safely convert a USD string/number to integer cents (never floats stored in DB).
 * Supports accounting parenthesized negatives like "($15,000.00)" when allowNegative is true.
 */
export function parseUsdToCents(
  val,
  fieldName,
  rowNum,
  { allowNull = true, defaultVal = null, allowNegative = false } = {}
) {
  const s = cleanStr(val);
  if (s === null) {
    if (defaultVal !== null) return defaultVal;
    if (allowNull) return null;
    throw new Error(`Row ${rowNum}: required currency field "${fieldName}" is blank.`);
  }

  let isParenNegative = false;
  let working = s;
  if (/^\(.*\)$/.test(working)) {
    isParenNegative = true;
    working = working.slice(1, -1);
  }

  const cleaned = working.replace(/[$,\s]/g, '');
  let num = Number(cleaned);
  if (!Number.isFinite(num)) {
    throw new Error(`Row ${rowNum}: invalid USD amount "${s}" in "${fieldName}".`);
  }
  if (isParenNegative) {
    num = -Math.abs(num);
  }
  if (!allowNegative && num < 0) {
    throw new Error(`Row ${rowNum}: negative USD amount "${s}" is not allowed in "${fieldName}".`);
  }

  return Math.round(num * 100);
}

/**
 * Format postal codes safely as TEXT, restoring leading zeros stripped by MS Access/Excel
 * (e.g. 8-digit US ZIP+4 "28060001" -> "02806-0001", 4-digit "2806" -> "02806").
 */
export function formatPostalCode(val) {
  const s = cleanStr(val);
  if (s === null) return null;
  if (/^\d{8}$/.test(s)) {
    const padded = `0${s}`;
    return `${padded.slice(0, 5)}-${padded.slice(5)}`;
  }
  if (/^\d{9}$/.test(s)) {
    return `${s.slice(0, 5)}-${s.slice(5)}`;
  }
  if (/^\d{4}$/.test(s)) {
    return `0${s}`;
  }
  return s;
}

/**
 * Safely parse an integer field (strips commas; rejects non-integers).
 */
export function parseIntSafe(val, fieldName, rowNum, { defaultVal = null, min = null, max = null } = {}) {
  const s = cleanStr(val);
  if (s === null) {
    return defaultVal;
  }

  const cleaned = s.replace(/,/g, '');
  const num = Number(cleaned);
  if (!Number.isFinite(num) || !Number.isInteger(num)) {
    throw new Error(`Row ${rowNum}: invalid integer "${s}" in "${fieldName}".`);
  }
  if (min !== null && num < min) {
    throw new Error(`Row ${rowNum}: "${fieldName}" value ${num} must be >= ${min}.`);
  }
  if (max !== null && num > max) {
    throw new Error(`Row ${rowNum}: "${fieldName}" value ${num} must be <= ${max}.`);
  }
  return num;
}

/**
 * Parse boolean fields gracefully across CSV and MS Access export conventions
 * (true/false, 1/0, -1/0, yes/no, y/n).
 */
export function parseBool(val, defaultVal = false) {
  const s = cleanStr(val);
  if (s === null) return defaultVal;
  const lower = s.toLowerCase();
  if (['true', '1', '-1', 'yes', 'y', 't', 'x'].includes(lower)) return true;
  if (['false', '0', 'no', 'n', 'f'].includes(lower)) return false;
  throw new Error(`Invalid boolean value "${s}". Expected true/false, yes/no, 1/0, or -1/0.`);
}

/**
 * Parse a date/timestamp string (ISO YYYY-MM-DD or US MM/DD/YYYY) into an ISO string.
 */
export function parseTimestamp(val, fieldName, rowNum) {
  const s = cleanStr(val);
  if (s === null) return null;

  // Handle US Access date format M/D/YYYY or MM/DD/YYYY explicitly to avoid locale ambiguity
  const usDateMatch = /^(\d{1,2})\/(\d{1,2})\/(\d{4})(?:\s+.*)?$/.exec(s);
  if (usDateMatch) {
    const [, mm, dd, yyyy] = usDateMatch;
    const isoCandidate = `${yyyy}-${mm.padStart(2, '0')}-${dd.padStart(2, '0')}T00:00:00Z`;
    const parsed = new Date(isoCandidate);
    if (!Number.isNaN(parsed.getTime())) {
      return parsed.toISOString();
    }
  }

  // Handle plain ISO date YYYY-MM-DD
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const parsed = new Date(`${s}T00:00:00Z`);
    if (!Number.isNaN(parsed.getTime())) {
      return parsed.toISOString();
    }
  }

  const parsed = new Date(s);
  if (Number.isNaN(parsed.getTime())) {
    throw new Error(`Row ${rowNum}: invalid date/timestamp "${s}" in "${fieldName}".`);
  }
  return parsed.toISOString();
}

/**
 * Format integer/BigInt cents into a USD currency display string using exact integer math.
 */
export function formatCentsUsd(cents) {
  const value = BigInt(cents ?? 0);
  const negative = value < 0n;
  const abs = negative ? -value : value;
  const dollars = abs / 100n;
  const rem = (abs % 100n).toString().padStart(2, '0');
  const dollarsFormatted = dollars.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  return `${negative ? '-' : ''}$${dollarsFormatted}.${rem}`;
}

/**
 * Idempotently ensure the MitFit brand, Shopify & Amazon channels, and
 * MAIN-WH (internal_master) + AMZ-FBA-US (marketplace_managed) locations exist.
 */
export async function ensureMitFitBaseline(client) {
  // 1. Brand: MitFit
  const brandRes = await client.query(
    `
    INSERT INTO core.brands (slug, name, default_currency, timezone, is_active)
    VALUES ('mitfit', 'MitFit', 'USD', 'America/New_York', TRUE)
    ON CONFLICT (slug) DO UPDATE
        SET name = EXCLUDED.name,
            updated_at = NOW()
    RETURNING id
    `
  );
  const brandId = brandRes.rows[0].id;

  // 2. Channels: Shopify and Amazon (avoid duplicating if already seeded under another code)
  const ensureChannel = async (platform, defaultCode, defaultName) => {
    const existing = await client.query(
      `
      SELECT id FROM core.sales_channels
      WHERE brand_id = $1 AND platform = $2
      ORDER BY created_at ASC
      LIMIT 1
      `,
      [brandId, platform]
    );
    if (existing.rows.length > 0) {
      return existing.rows[0].id;
    }

    const inserted = await client.query(
      `
      INSERT INTO core.sales_channels (brand_id, code, name, platform, currency, country_code, is_active)
      VALUES ($1, $2, $3, $4, 'USD', 'US', TRUE)
      ON CONFLICT (brand_id, code) DO UPDATE
          SET name = EXCLUDED.name,
              updated_at = NOW()
      RETURNING id
      `,
      [brandId, defaultCode, defaultName, platform]
    );
    return inserted.rows[0].id;
  };

  const shopifyChannelId = await ensureChannel('shopify', 'mitfit-shopify-us', 'MitFit Shopify US');
  const amazonChannelId = await ensureChannel('amazon', 'mitfit-amazon-us', 'MitFit Amazon US');

  // 3. Locations: MAIN-WH (internal_master, supports portfolio-shared brand_id IS NULL)
  //    & AMZ-FBA-US (marketplace_managed)
  const existingMainWh = await client.query(
    `
    SELECT id
    FROM core.locations
    WHERE code = 'MAIN-WH'
      AND (brand_id IS NULL OR brand_id = $1)
    ORDER BY (brand_id IS NULL) DESC, created_at ASC
    LIMIT 1
    `,
    [brandId]
  );

  let mainWarehouseId;
  if (existingMainWh.rows.length > 0) {
    mainWarehouseId = existingMainWh.rows[0].id;
    await client.query(
      `
      UPDATE core.locations
      SET location_type       = 'warehouse',
          inventory_authority = 'internal_master',
          is_active           = TRUE,
          updated_at          = NOW()
      WHERE id = $1
      `,
      [mainWarehouseId]
    );
  } else {
    const mainWhRes = await client.query(
      `
      INSERT INTO core.locations (
          brand_id, code, name, location_type, inventory_authority, country_code, is_active
      )
      VALUES ($1, 'MAIN-WH', 'MitFit Main Warehouse', 'warehouse', 'internal_master', 'US', TRUE)
      ON CONFLICT (brand_id, code) DO UPDATE
          SET location_type       = EXCLUDED.location_type,
              inventory_authority = EXCLUDED.inventory_authority,
              is_active           = TRUE,
              updated_at          = NOW()
      RETURNING id
      `,
      [brandId]
    );
    mainWarehouseId = mainWhRes.rows[0].id;
  }

  const fbaRes = await client.query(
    `
    INSERT INTO core.locations (
        brand_id, code, name, location_type, inventory_authority, country_code, is_active
    )
    VALUES ($1, 'AMZ-FBA-US', 'Amazon FBA US', 'marketplace_fba', 'marketplace_managed', 'US', TRUE)
    ON CONFLICT (brand_id, code) DO UPDATE
        SET location_type       = EXCLUDED.location_type,
            inventory_authority = EXCLUDED.inventory_authority,
            is_active           = TRUE,
            updated_at          = NOW()
    RETURNING id
    `,
    [brandId]
  );
  const fbaLocationId = fbaRes.rows[0].id;

  return {
    brandId,
    shopifyChannelId,
    amazonChannelId,
    mainWarehouseId,
    fbaLocationId,
  };
}
