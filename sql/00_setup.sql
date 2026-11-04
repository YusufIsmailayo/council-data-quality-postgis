-- Extensions and schemas. Safe to re-run.
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pg_trgm;        -- trigram similarity for fuzzy names
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;  -- levenshtein()

CREATE SCHEMA IF NOT EXISTS bronze;  -- raw bytes exactly as downloaded
CREATE SCHEMA IF NOT EXISTS silver;  -- parsed and typed
CREATE SCHEMA IF NOT EXISTS dq;      -- data-quality checks (views)
CREATE SCHEMA IF NOT EXISTS gold;    -- question-led outputs

-- Bronze: one row per downloaded file. Content is kept as bytea so nothing is
-- re-encoded; the SHA-256 is re-checked in SQL by dq.reconciliation.
CREATE TABLE IF NOT EXISTS bronze.raw_file (
    path          text PRIMARY KEY,
    kind          text NOT NULL,
    source_url    text NOT NULL,
    sha256        text NOT NULL,        -- as recorded in manifest.json at download time
    bytes         bigint NOT NULL,
    retrieved_at  timestamptz NOT NULL,
    la_code       text,                 -- FSA authority code, for FHRS files
    content       bytea NOT NULL
);

-- The authorities in scope: FSA code mapped to ONS LAD code (from pipeline/config.py).
CREATE TABLE IF NOT EXISTS bronze.authority_scope (
    fsa_code  text PRIMARY KEY,
    name      text NOT NULL,
    lad_code  text NOT NULL
);
