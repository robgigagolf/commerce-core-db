-- Migration 0005: Ad Spend Attribution & AI / Agentic Layer
-- Tables: core.ad_spend_daily, ai.knowledge_embeddings, ai.agent_actions

-- 1. Daily Paid Media Ad Spend (Meta, Google, Amazon Ads, TikTok Ads, Pinterest)
CREATE TABLE core.ad_spend_daily (
    id                     UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id               UUID           NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    ad_account_id          UUID           NOT NULL,
    spend_date             DATE           NOT NULL,
    campaign_id            TEXT,
    campaign_name          TEXT,
    adset_id               TEXT,
    adset_name             TEXT,
    currency               CHAR(3)        NOT NULL DEFAULT 'USD',
    spend_cents            BIGINT         NOT NULL DEFAULT 0 CHECK (spend_cents >= 0),
    impressions            BIGINT         NOT NULL DEFAULT 0 CHECK (impressions >= 0),
    clicks                 BIGINT         NOT NULL DEFAULT 0 CHECK (clicks >= 0),
    platform_conversions   NUMERIC(12, 2) NOT NULL DEFAULT 0 CHECK (platform_conversions >= 0),
    platform_revenue_cents BIGINT         NOT NULL DEFAULT 0 CHECK (platform_revenue_cents >= 0),
    raw_payload            JSONB          NOT NULL DEFAULT '{}'::jsonb,
    created_at             TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    updated_at             TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_ad_spend_daily_grain
        UNIQUE NULLS NOT DISTINCT (ad_account_id, spend_date, campaign_id, adset_id),
    CONSTRAINT fk_ad_spend_daily_ad_account
        FOREIGN KEY (ad_account_id, brand_id)
        REFERENCES core.ad_accounts (id, brand_id) ON DELETE RESTRICT
);

CREATE INDEX idx_ad_spend_daily_brand_date
    ON core.ad_spend_daily (brand_id, spend_date DESC);

CREATE TRIGGER trg_ad_spend_daily_set_updated_at
    BEFORE UPDATE ON core.ad_spend_daily
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 2. AI Knowledge Embeddings (pgvector HNSW, Zero PII Allowed)
CREATE TABLE ai.knowledge_embeddings (
    id           UUID                    PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id     UUID                    NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    source_type  TEXT                    NOT NULL
                                         CHECK (source_type IN (
                                             'product',
                                             'faq',
                                             'playbook',
                                             'ad_creative',
                                             'policy',
                                             'sop',
                                             'catalog_note'
                                         )),
    source_id    UUID,
    chunk_index  INTEGER                 NOT NULL DEFAULT 0 CHECK (chunk_index >= 0),
    title        TEXT,
    content      TEXT                    NOT NULL,
    content_hash TEXT,
    embedding    extensions.vector(1536) NOT NULL,
    metadata     JSONB                   NOT NULL DEFAULT '{}'::jsonb,
    created_at   TIMESTAMPTZ             NOT NULL DEFAULT NOW(),
    updated_at   TIMESTAMPTZ             NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_knowledge_embeddings_hnsw
    ON ai.knowledge_embeddings
    USING hnsw (embedding extensions.vector_cosine_ops);

CREATE INDEX idx_knowledge_embeddings_brand_source
    ON ai.knowledge_embeddings (brand_id, source_type, source_id);

CREATE TRIGGER trg_knowledge_embeddings_set_updated_at
    BEFORE UPDATE ON ai.knowledge_embeddings
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();

-- 3. Auditable Human-in-the-Loop Agent Actions Proposal Log
CREATE TABLE ai.agent_actions (
    id               UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    brand_id         UUID        NOT NULL REFERENCES core.brands(id) ON DELETE RESTRICT,
    agent_name       TEXT        NOT NULL,
    action_type      TEXT        NOT NULL,
    status           TEXT        NOT NULL DEFAULT 'proposed'
                                 CHECK (status IN (
                                     'proposed',
                                     'approved',
                                     'executed',
                                     'rejected'
                                 )),
    payload          JSONB       NOT NULL DEFAULT '{}'::jsonb,
    rationale        TEXT        NOT NULL,
    reviewed_by      TEXT,
    reviewed_at      TIMESTAMPTZ,
    executed_at      TIMESTAMPTZ,
    execution_result JSONB,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_agent_actions_brand_status_created
    ON ai.agent_actions (brand_id, status, created_at DESC);

CREATE INDEX idx_agent_actions_agent_created
    ON ai.agent_actions (agent_name, created_at DESC);

CREATE TRIGGER trg_agent_actions_set_updated_at
    BEFORE UPDATE ON ai.agent_actions
    FOR EACH ROW EXECUTE FUNCTION core.set_updated_at();
