-- insure-eval schema. Run against the local pgvector database only.
-- Chunks live in their own schema alongside the pipeline tables; this does
-- not fork the pipeline schema. Page-level evidence is carried through at
-- chunk time. Rule ids are text, matching RuleResult.rule_id in app/db.py.
CREATE EXTENSION IF NOT EXISTS vector;
CREATE SCHEMA IF NOT EXISTS insure_eval;

CREATE TABLE IF NOT EXISTS insure_eval.submission_chunks (
    chunk_id      TEXT PRIMARY KEY,
    submission_id TEXT NOT NULL,
    page          INT  NOT NULL,
    section       TEXT NOT NULL,
    rule_ids      TEXT[] DEFAULT '{}',
    chunk_text    TEXT NOT NULL,
    search_text   TEXT NOT NULL,
    -- 384 = all-MiniLM-L6-v2. Switching embedding models means changing
    -- this dimension and re-indexing; record the model with every run.
    embedding     vector(384),
    fts           tsvector GENERATED ALWAYS AS
                  (to_tsvector('english', search_text)) STORED,
    created_at    TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_insure_chunks_embedding
    ON insure_eval.submission_chunks USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS idx_insure_chunks_fts
    ON insure_eval.submission_chunks USING gin (fts);
CREATE INDEX IF NOT EXISTS idx_insure_chunks_submission
    ON insure_eval.submission_chunks (submission_id, page);
