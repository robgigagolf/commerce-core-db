# Commerce Core DB — Architecture & Engineering Blueprint

> **Purpose:** This document is the governing specification ("constitution") for the shared multi-brand, multi-channel PostgreSQL database hosted on **Supabase**. All schema design, SQL migrations, Row-Level Security (RLS) policies, and AI/agent integrations generated in Antigravity MUST conform to these rules.

---

## 1. Strategic Vision

This database is the **independent source of truth** for an ecommerce portfolio spanning multiple brands, storefronts, and marketplaces.

* **Platforms are replaceable pipes:** Shopify, Amazon, TikTok Shop, Meta/Google Ads, and future headless engines (e.g., Medusa, BigCommerce) plug into this database via sync workers and channel mapping tables. Switching a checkout engine or storefront must never require rebuilding historical catalog, inventory, customer, or financial data.
* **PostgreSQL owns inventory:** For all merchant-fulfilled inventory, this database is the authoritative stock ledger—managing inbound Vendor Purchase Orders, stock reservations, component deductions, and outbound availability syncs to every connected sales channel.
* **Phase 1 target:** Deliver a clean, production-ready deployment for **MitFit** (Shopify + Amazon) with full vendor/PO inventory wiring and isolated customer PII.
* **Phase 2 & 3 readiness:** Bake in non-breaking structural hooks for ad-spend attribution, `pgvector` AI agents, and complex **3-component assembled products** (Bill of Materials / configurable builds) required when onboarding the flagship **$2M brand**.

---

## 2. Non-Negotiable Rules (For Antigravity & Contributors)

1. **Database-as-Code Only:** Never make ad-hoc schema changes in the Supabase Studio dashboard. Every change MUST be authored as a forward-only, timestamped SQL file inside `supabase/migrations/` and committed to GitHub.
2. **Strict 4-Schema Isolation:** Never place business tables in the `public` schema. All objects belong in one of four schemas: `core`, `pii`, `analytics`, or `ai`.
3. **Multi-Brand First:** Every operational table MUST include `brand_id UUID NOT NULL REFERENCES core.brands(id)` (either directly or via a parent foreign key) so portfolio brands stay cleanly partitioned while enabling cross-brand rollups.
4. **Money in Integer Cents:** Never use `FLOAT`, `REAL`, or `DOUBLE PRECISION` for money. Store all monetary values as `BIGINT` in minor currency units (`_cents` suffix, e.g., `unit_cogs_cents`, `total_cents`) alongside ISO-4217 `CHAR(3)` currency codes.
5. **Immutable Historical Snapshots:** Always snapshot `sku_snapshot`, `title_snapshot`, and `unit_cogs_cents` onto order line items (and component line items) at purchase time. Future supplier price changes must NEVER rewrite historical margin reports.
6. **Idempotent Inventory Ledger:** Never mutate stock counts without writing a corresponding row to `core.inventory_ledger` carrying a globally unique `idempotency_key`. Duplicate webhooks or retries must fail safely (`ON CONFLICT DO NOTHING`) without double-deducting inventory.
7. **Zero Payment Card Data:** Never store PANs, CVVs, or raw payment tokens. Store only gateway names, payment statuses, transaction references, and fee amounts to stay outside PCI-DSS scope.
8. **Zero PII in `analytics` or `ai`:** AI agents, BI dashboards, and `pgvector` embeddings MUST NEVER have read access to the `pii` schema or embed raw names, emails, phone numbers, or street addresses.
9. **RLS Enabled Everywhere:** Enable Row-Level Security (`ALTER TABLE ... ENABLE ROW LEVEL SECURITY`) on every table in `core`, `pii`, and `ai` by default, with deny-all posture for `anon` and `authenticated` browser roles unless explicitly granted.
10. **Raw Payloads Preserved:** Channel ingestion tables (`orders`, `ad_spend_daily`, `channel_listings`) MUST include a `raw_payload JSONB NOT NULL DEFAULT '{}'::jsonb` column alongside normalized columns to absorb third-party API changes without data loss.

---

## 3. Four-Schema Security Architecture

| Schema | Responsibility | Allowed Database Roles |
| :--- | :--- | :--- |
| **`core`** | Brands, channels, master catalog, attributes, BOMs, channel listings, vendors, POs, inventory ledger, stock outbox, anonymized customers, orders, fulfillments, ad spend | `service_role` / backend sync workers (n8n, Edge Functions, Airbyte), internal admin apps |
| **`pii`** | Customer names, emails, phones, shipping/billing addresses, consent & erasure timestamps | Strictly scoped server-side fulfillment/support services ONLY. **Zero grants to analytics or AI roles.** |
| **`analytics`** | Read-only SQL views & materialized views (MER, Blended CAC, New-Customer CAC, LTV, Inventory Days-on-Hand, Contribution Margin) | `agent_analyst` (read-only AI role), BI tools, executive dashboards |
| **`ai`** | `pgvector` embeddings (products, FAQs, playbooks, ad creatives), agent memory, and auditable `agent_actions` proposal log | `agent_analyst` (read on embeddings, insert-only on `agent_actions` proposals), orchestration services |

---

## 4. Core Domain Design

### 4.1 Portfolio & Channel Topology
* **`core.brands`**: Top-level portfolio entities (`mitfit` / "MitFit", `gigagolf` / "GigaGolf", `pursuit` / "Pursuit", `ashley-elaine` / "Ashley Elaine", and future portfolio brands).
* **`core.sales_channels`**: Each storefront or marketplace connection per brand. Supported `platform` values: `'shopify'`, `'amazon'`, `'tiktok_shop'`, `'medusa'`, `'bigcommerce'`, `'wholesale'`.
* **`core.ad_accounts`**: Linked paid media accounts (`meta`, `tiktok_ads`, `google_ads`, `amazon_ads`, `pinterest`).
* **Cross-Brand Selling Model (Storefront `brand_id` vs. Product-Owner `brand_id`)**:
  * **Storefront / Channel Brand (`brand_id`)**: On `core.orders`, `core.channel_listings`, and `core.inventory_sync_outbox`, `brand_id` identifies the **selling storefront's brand** (e.g., `gigagolf` when a MitFit SKU is listed and sold on GigaGolf.com). `analytics.v_daily_unit_economics` aggregates revenue, COGS, fees, and ad spend by storefront `orders.brand_id`.
  * **Product-Owner Brand (`brand_id`)**: On `core.products`, `core.product_variants`, `core.inventory_levels`, `core.inventory_ledger`, `core.order_items`, `core.order_item_components`, `core.purchase_order_items`, and `core.po_receipts`, `brand_id` identifies the **SKU/product owner's brand** (e.g., `mitfit`, `gigagolf`, `pursuit`, `ashley-elaine`), enabling cross-brand storefront orders, cross-brand BOM kits, and clean product-brand margin/inventory rollups.
  * **Portfolio-Shared Infrastructure (`brand_id IS NULL`)**: Physical warehouses (`MAIN-WH`), shared suppliers (e.g., vendor `130`), and multi-brand container POs use `brand_id IS NULL`. Whenever stock changes at an `internal_master` warehouse, `core.enqueue_inventory_sync()` pushes updates to **every active, sync-enabled, non-FBA channel listing for that `variant_id` across all brands**.

### 4.2 Master Product Catalog, Attributes & 3-Model Assemblies (BOM)
Designed to serve MitFit's clean SKU structure today (including future color/style/size variants) and seamlessly absorb the flagship brand's **3-model-number combined products** without refactoring.

* **`core.products`**: Parent product container (`product_code` optional internal family code with partial unique index per brand, nullable `handle` with partial unique index where non-null so internal component families do not need fake URL slugs, `title`, `description`, `product_type`, `status`, `tags`, `attributes JSONB`).
* **`core.product_variants`**: Canonical SKU level.
  * `sku` (unique per brand), `model_number` (internal/manufacturer model reference), `barcode` (UPC/EAN).
  * `option_values JSONB` (e.g., `{"color": "Navy", "size": "L", "style": "Fitted"}`) — supports arbitrary color/style/size attributes cleanly for MitFit and future products.
  * `variant_type`: `CHECK (variant_type IN ('simple', 'component', 'bundle', 'configurable'))`
    * `'simple'`: Standard standalone finished good (MitFit v1 default).
    * `'component'`: Stocked raw/individual model number consumed when building an assembled product (e.g., Model A, Model B, Model C).
    * `'bundle'`: Pre-defined kit mapped to fixed components in `core.bom_components`.
    * `'configurable'`: Sold product dynamically assembled from multiple chosen component model numbers at checkout (e.g., 3 selected model numbers combined into 1 ordered item).
  * `msrp_cents`, `current_cogs_cents` (weighted average or latest landed cost), `weight_grams`, `track_inventory BOOLEAN`, `sort_order SMALLINT`, `do_not_order BOOLEAN` (suppresses reorder alerts/suggestions for discontinued or phase-out SKUs).
* **`core.bom_components`**: Static Bill of Materials for `'bundle'` or standard assembled SKUs (`parent_variant_id`, `component_variant_id`, `quantity_required`).
* **`core.channel_listings`**: Maps one canonical `variant_id` to each sales channel without overwriting channel-specific pricing or titles:
  * Supports **Shopify** (`external_product_id`, `external_variant_id`), **Amazon** (`asin`, `fnsku`, `external_sku` / Seller SKU, `fulfillment_channel` IN `'FBM' | 'FBA'`), and **TikTok Shop** (`compliance_metadata JSONB`).
  * `price_cents_override`, `safety_stock_override` (per-channel buffer to prevent marketplace oversells), `sync_inventory BOOLEAN`.

### 4.3 Inventory Source of Truth, Multi-Location & Outbound Sync
PostgreSQL is the master ledger for inventory.

* **`core.locations`**: Physical and virtual stock pools (`brand_id` nullable for portfolio-shared warehouses like `MAIN-WH`, or brand-scoped for marketplace accounts).
  * `location_type`: `'warehouse'`, `'3pl'`, `'marketplace_fba'`, `'marketplace_fbt'`, `'retail'`.
  * `inventory_authority`:
    * `'internal_master'` — PostgreSQL owns the count and pushes availability outbound to Shopify, Amazon FBM, TikTok Shop, etc.
    * `'marketplace_managed'` — Marketplace physically holds stock (e.g., Amazon FBA); PostgreSQL tracks inbound transfers and reconciles balances from marketplace inventory reports.
* **`core.inventory_ledger`** (Append-Only Audit Log):
  * Every stock movement inserts a row with `variant_id`, `location_id`, `quantity_delta` (non-zero integer), `reason` (`'po_receipt'`, `'sale'`, `'component_consumption'`, `'cancellation'`, `'return'`, `'transfer_in'`, `'transfer_out'`, `'cycle_count'`, `'adjustment'`, `'fba_reconciliation'`, `'defective'`, `'damaged'`), `reference_type`, `reference_id`, `unit_cost_cents`, and **`idempotency_key TEXT NOT NULL UNIQUE`**.
* **`core.inventory_levels`** (Fast Materialized State):
  * Composite PK `(variant_id, location_id)`.
  * Columns: `on_hand`, `reserved`, `incoming` (open PO qty), `safety_stock`, `bin_location` (e.g., `#1BB`, `H3BB`), `reorder_point` (manual par-level reorder trigger), and generated column `available = GREATEST(on_hand - reserved - safety_stock, 0)`.
  * Updated atomically inside the same database transaction/function whenever a row is written to `core.inventory_ledger` or a PO is submitted/received.
* **`core.inventory_sync_outbox`** (Outbound Channel Push Queue):
  * Whenever `available` changes on an `'internal_master'` location, a trigger/function enqueues target `(channel_id, variant_id, target_quantity)` rows here.
  * Sync workers (Supabase Edge Functions or n8n) drain this outbox with retry/backoff to update Shopify Inventory Levels and Amazon FBM listings—keeping channel APIs completely decoupled from database transactions.

### 4.4 Vendors, Portfolio Procurement & Inbound Supply Chain
Wires procurement directly into stock levels and accurate landed COGS, supporting both brand-scoped and **portfolio-shared** (`brand_id IS NULL`) suppliers, warehouses, and multi-brand container POs.

* **`core.vendors`**: Supplier directory (`brand_id` nullable for portfolio-shared suppliers; `name`, `code`, `account_number`, `contact_name`, `contact_email`, `phone`, `address`, `city`, `state_province`, `postal_code` as `TEXT` to preserve leading zeros, `country`, `country_of_origin`, `payment_terms`, `default_lead_time_days`, `currency`, `notes`).
* **`core.vendor_skus`**: Links `vendor_id` to `variant_id` with `vendor_sku` (supplier's model/part number), `unit_cost_cents`, `moq` (minimum order quantity), `case_pack_qty`, `lead_time_days`, `target_cover_days` (post-lead-time days-of-cover target, default `30`), `is_preferred`.
* **`core.purchase_orders`**:
  * `po_number` (unique per brand, or portfolio-unique when `brand_id IS NULL` for multi-brand container POs), `vendor_id`, `destination_location_id`, `status` (`'draft'`, `'submitted'`, `'in_transit'`, `'partially_received'`, `'received'`, `'cancelled'`).
  * Lifecycle & logistics: `ordered_at`, `shipped_at`, `expected_at`, `received_at`, `reconciled_at`, `transit_method`, `tracking_number`, `vendor_invoice_number`, `payment_notes`.
  * Cost tracking: `subtotal_cents`, `vendor_shipping_cents`, `freight_cents`, `duties_tariffs_cents`, `other_fees_cents` (enables landed COGS allocation).
* **`core.purchase_order_items`**:
  * `purchase_order_id`, `brand_id NOT NULL` (isolates each SKU's brand even inside a shared container PO), `variant_id`, `vendor_sku_snapshot`, `line_description`, `qty_ordered`, `qty_received`, `qty_backordered`, `unit_cost_cents`, `expected_unit_cost_cents`, `actual_unit_cost_cents`, `allocated_landed_cost_cents`.
* **`core.po_shipments`**:
  * Tracks partial shipments against a single parent PO (`purchase_order_id`, `shipment_number`, `legacy_po_number` for collapsed split backorder POs, `transit_method`, `tracking_number`, `vendor_invoice_number`, `vendor_shipping_cents`, `shipped_at`, `expected_at`, `received_at`, `reconciled_at`).
* **`core.po_receipts`**:
  * Logs partial or full receiving events against a PO item and optional `po_shipment_id` (`po_item_id`, `po_shipment_id`, `qty_received`, `received_at`, `received_by`, `notes`).
  * **Atomic DB Function (`core.receive_po_item`)**: Validates quantities, inserts a `po_receipt` (with optional `po_shipment_id`), decrements `incoming` for the line item's `brand_id`, writes a `'po_receipt'` entry to `core.inventory_ledger`, increments `on_hand`, recalculates weighted-average `current_cogs_cents` on `core.product_variants`, and enqueues outbound stock updates in `core.inventory_sync_outbox`.
* **`core.po_payments`**:
  * Tracks vendor deposits, balance payments, credit memos, and refunds (`vendor_id`, optional `purchase_order_id`, `legacy_po_number`, `payment_type` IN `'deposit' | 'balance' | 'credit_memo' | 'refund'`, `invoice_number`, positive `amount_cents`, `paid_at`, `reconciled_at`, `description`, `notes`) — replacing legacy negative-amount deposit POs.
* **`core.po_landed_costs`**:
  * Captures third-party ocean/air freight, duties/tariffs, drayage, and brokerage bills (`purchase_order_id`, optional `po_shipment_id`, `payee_vendor_id`, `cost_type`, `invoice_number`, `amount_cents`, `allocation_method` IN `'value' | 'weight' | 'quantity'`, `paid_at`).

### 4.5 Customers & Strictly Isolated PII Vault
* **`core.customers`**: Anonymized analytical anchor (`id`, `brand_id`, `email_hash` SHA-256 of normalized lowercase email with partial unique index where non-null, `country_code`, `region_code`, `marketing_opt_in`, `first_order_at`). Allows NULL `email_hash` so masked Amazon/TikTok buyer records ingest cleanly.
* **`core.customer_channel_identities`**: Maps `customer_id` to `(channel_id, external_customer_id)`.
* **`pii.customer_profiles`**: Locked vault (`customer_id` PK/FK, `full_name`, `email`, `phone`, `default_shipping_addr JSONB`, `default_billing_addr JSONB`, `erased_at`). Wiping fields on GDPR/CCPA erasure preserves 100% of historical revenue, COGS, and CAC integrity.

### 4.6 Unified Orders, Component Consumption & Fulfillments
* **`core.orders`**: Normalized orders across Shopify, Amazon, TikTok Shop, and future platforms.
  * Tracks `subtotal_cents`, `discount_cents`, `shipping_charged_cents`, `tax_cents`, `total_cents`, `refunded_cents`.
  * Explicit margin transparency: `payment_gateway`, `processing_fee_cents`, `platform_fee_cents` (Shopify 3P surcharge, Amazon referral/FBA fees, TikTok commission).
  * Attribution & lifecycle: `is_first_order`, `utm_source`, `utm_medium`, `utm_campaign`, `ordered_at`, `raw_payload`.
* **`core.order_items`**: Sold line items (`order_id`, `variant_id`, `sku_snapshot`, `title_snapshot`, `quantity`, `unit_price_cents`, `line_discount_cents`, `unit_cogs_cents`, `configuration JSONB` for custom specs).
* **`core.order_item_components`** *(The 3-Model-Number Breadcrumb)*:
  * Links 1 `order_item_id` to `N` consumed component SKUs (`component_variant_id`, `component_sku_snapshot`, `model_number_snapshot`, `quantity_consumed`, `unit_cogs_cents`).
  * When a single configured product combines 3 model numbers, this table records all 3 components so `core.inventory_ledger` deducts stock for each individual model number and rolls up exact total COGS onto the parent order item.
* **`core.fulfillments`**: Carrier, tracking number, fulfillment location, status, actual postage/3PL `shipping_cost_cents`, `shipped_at`, `delivered_at`.

### 4.7 Ad Spend & AI / Agentic Layer
* **`core.ad_spend_daily`**: Daily campaign/adset spend, impressions, clicks, and platform-reported conversions (`UNIQUE NULLS NOT DISTINCT` on `ad_account_id, spend_date, campaign_id, adset_id`).
* **`ai.knowledge_embeddings`**: `pgvector` HNSW-indexed chunks (`vector(1536)` with `vector_cosine_ops`) for products, FAQs, brand voice playbooks, and ad creatives. Zero PII allowed.
* **`ai.agent_actions`**: Human-in-the-loop audit trail (`agent_name`, `action_type`, `status` IN `'proposed' | 'approved' | 'executed' | 'rejected'`, `payload JSONB`, `rationale`). Agents propose PO reorders, stock alerts, or budget shifts here before execution.

---

## 5. Critical Transactional Flows

1. **Inbound Stock (PO Receiving):**
   `PO Submitted` → increments `inventory_levels.incoming` → `Warehouse Receives Units` → calls `core.receive_po_item()` → atomically writes `po_receipts`, writes `'po_receipt'` to `inventory_ledger`, updates `on_hand` & weighted-average `current_cogs_cents`, and enqueues `inventory_sync_outbox` rows for connected channels.
2. **Outbound Order Deduction (Shopify / Amazon / TikTok):**
   `Channel Order Webhook / Poll` → upserts `core.customers` + `pii.customer_profiles` → inserts `core.orders` + `core.order_items` → if item is `'simple'`, deducts `variant_id`; if `'bundle'` or `'configurable'`, resolves component model numbers into `core.order_item_components` and deducts each component from `inventory_ledger` using deterministic `idempotency_key` (`sale:{channel_id}:{external_order_id}:{line_id}:{component_variant_id}`) → enqueues `inventory_sync_outbox` for all *other* channels sharing that warehouse.
3. **Amazon FBA vs. FBM Handling:**
   * **FBM orders** deduct from an `'internal_master'` warehouse location and trigger outbound stock updates to Shopify.
   * **FBA orders** deduct from MitFit's `'marketplace_managed'` FBA location (`sync_inventory = FALSE` outbound), reconciled daily against Amazon FBA inventory reports.
4. **AI Agent Querying:**
   Agents connect using the restricted `agent_analyst` Postgres role (`USAGE` on `analytics` and `ai` only). They can compute days-of-inventory-remaining, reorder triggers based on `vendor_skus.lead_time_days`, and daily MER/CAC without any database-level permission to query `pii`.

---

## 6. Repository Structure & Database-as-Code Workflow

```text
commerce-core-db/
├── ARCHITECTURE.md                       # This specification (read first by Antigravity)
├── supabase/
│   ├── config.toml                       # Supabase CLI local & project config
│   ├── seed.sql                          # Idempotent local seed data (MitFit brand, Shopify/Amazon channels, sample vendor & SKUs)
│   └── migrations/
│       ├── 0001_extensions_and_schemas.sql   # pgvector + core, pii, analytics, ai schemas
│       ├── 0002_portfolio_and_catalog.sql    # brands, channels, products, variants, BOMs, channel_listings
│       ├── 0003_inventory_and_procurement.sql# locations, ledger, levels, outbox, vendors, POs, atomic functions
│       ├── 0004_customers_pii_and_orders.sql # customers, pii vault, orders, order_items, components, fulfillments
│       ├── 0005_ad_spend_and_ai.sql          # ad_accounts, ad_spend_daily, embeddings, agent_actions
│       ├── 0006_rls_roles_and_views.sql      # RLS policies, agent_analyst role, analytics views
├── .github/
│   └── workflows/
│       └── deploy-migrations.yml         # Automated `supabase db push --remote --yes` on push to main
└── docs/
    └── sync-contracts/                   # Webhook payload maps (Shopify, Amazon SP-API, TikTok)
```

### Standard Development Loop (Antigravity + GitHub)
1. Author or modify migrations inside `supabase/migrations/` using timestamped filenames (`YYYYMMDDHHMMSS_description.sql`).
2. Test locally (`supabase db reset`) against `supabase/seed.sql` to verify constraints, triggers, functions, and RLS policies.
3. Commit and push to a feature branch, open a Pull Request, and merge to `main`.
4. GitHub Actions automatically applies new migrations to the remote Supabase project via `supabase db push --remote --yes` (using `SUPABASE_ACCESS_TOKEN`, `SUPABASE_DB_PASSWORD`, and `SUPABASE_PROJECT_ID` repository secrets).

---

## 7. Phased Delivery Roadmap

### Phase 1 — MitFit Production Foundation (Build Now)
* Deploy Migrations `0001` through `0006` to Supabase via GitHub Actions.
* Seed **MitFit** brand, **Shopify** channel, **Amazon** channel, primary warehouse location (`internal_master`), Amazon FBA location (`marketplace_managed`), initial vendors, and MitFit SKUs.
* Wire atomic SQL functions for:
  * `core.record_inventory_movement(...)` (idempotent ledger + level update + outbox enqueue)
  * `core.receive_po_item(...)` (PO receiving + landed COGS update)
  * `analytics.v_daily_unit_economics` & `analytics.v_inventory_reorder_alerts` (flags SKUs where days-of-supply < vendor lead time).

### Phase 2 — Live Channel Sync & AI Copilot
* Connect MitFit Shopify webhooks (orders, refunds, fulfillments) and Amazon SP-API order/FBA sync into `core` + `pii`.
* Enable outbox worker to push authoritative stock levels from PostgreSQL → Shopify and Amazon FBM.
* Wire Meta / Google / Amazon Ads spend ingestion into `core.ad_spend_daily`.
* Populate `ai.knowledge_embeddings` with MitFit catalog & policy data and connect read-only `agent_analyst` workflows.

### Phase 3 — Flagship $2M Brand Onboarding
* Insert new brand row in `core.brands` and register channels (Shopify Advanced / Authorize.Net / B2B).
* Load individual component model numbers (`variant_type = 'component'`) and parent configurable/bundled products (`variant_type IN ('configurable', 'bundle')`) into `core.product_variants` and `core.bom_components`.
* Activate `core.order_item_components` ingestion to automatically resolve and deduct all 3 component model numbers per sold unit.
* Roll up portfolio-wide margin, inventory valuation, and channel fee analytics across all brands from one unified `analytics` schema.