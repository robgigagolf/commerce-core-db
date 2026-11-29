-- Migration 0001: Extensions and 4-Schema Architecture
-- Enforces strict schema isolation: no business tables in public.
-- Business objects live exclusively in core, pii, analytics, and ai.

-- 1. Extensions schema & extensions
CREATE SCHEMA IF NOT EXISTS extensions;

CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- 2. Four-Schema Architecture (ARCHITECTURE.md Section 2 & 3)
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS pii;
CREATE SCHEMA IF NOT EXISTS analytics;
CREATE SCHEMA IF NOT EXISTS ai;

COMMENT ON SCHEMA core IS
    'Operational commerce source of truth: brands, channels, catalog, BOMs, inventory ledger/outbox, vendors, POs, anonymized customers, orders, fulfillments, and ad spend.';

COMMENT ON SCHEMA pii IS
    'Strictly isolated customer PII vault (names, emails, phones, addresses, consent/erasure metadata). Zero access for analytics or AI roles.';

COMMENT ON SCHEMA analytics IS
    'Read-only SQL views and unit-economics / reorder reporting with zero PII.';

COMMENT ON SCHEMA ai IS
    'pgvector embeddings (zero PII) and human-in-the-loop agent_actions proposal audit log.';

-- 3. Shared updated_at trigger helper (lives in core, never public)
CREATE OR REPLACE FUNCTION core.set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := NOW();
    RETURN NEW;
END;
$$;
