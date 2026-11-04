-- Reconciliation: every check has an expected figure, an actual figure and a pass flag.
-- pipeline/gate.py reads this view and stops the run (exit 1) if any check fails.
--
-- Published targets used:
--   * <ItemCount> in each FHRS XML file header (published by the FSA in the file itself)
--   * EstablishmentCount per authority from the FSA API /Authorities (published separately)
-- Everything else is internal consistency (nothing lost or invented between layers).

CREATE OR REPLACE VIEW dq.reconciliation AS
WITH silver_counts AS (
    SELECT file_la_code AS la_code, count(*) AS n, count(DISTINCT fhrsid) AS n_distinct
    FROM silver.establishment GROUP BY file_la_code
)
-- 1. Published: file header ItemCount = rows loaded
SELECT 'rows_match_file_item_count' AS check_name, h.la_code,
       h.item_count::bigint AS expected, coalesce(s.n, 0) AS actual,
       'FSA file header <ItemCount>' AS target_source
FROM silver.fsa_file_header h LEFT JOIN silver_counts s USING (la_code)
UNION ALL
-- 2. Published: API EstablishmentCount = rows loaded
SELECT 'rows_match_api_establishment_count', p.la_code,
       p.establishment_count, coalesce(s.n, 0),
       'FSA API /Authorities EstablishmentCount'
FROM silver.fsa_authority_published p LEFT JOIN silver_counts s USING (la_code)
UNION ALL
-- 3. Internal: XML parser row count = raw text count of <EstablishmentDetail> tags
SELECT 'rows_match_raw_tag_count', h.la_code, h.detail_tag_count, coalesce(s.n, 0),
       'count of <EstablishmentDetail> in the raw file'
FROM silver.fsa_file_header h LEFT JOIN silver_counts s USING (la_code)
UNION ALL
-- 4. Internal: FHRSID present and unique within each file
SELECT 'fhrsid_present_and_unique', s.la_code, s.n, s.n_distinct, 'internal'
FROM silver_counts s
UNION ALL
-- 5. Internal: every record's own LocalAuthorityCode agrees with the file it came from
SELECT 'record_la_code_matches_file', a.fsa_code, 0,
       (SELECT count(*) FROM silver.establishment e
         WHERE e.file_la_code = a.fsa_code AND e.la_code IS DISTINCT FROM e.file_la_code),
       'internal'
FROM bronze.authority_scope a
UNION ALL
-- 6. Every in-scope authority actually has a file, a header and an API entry
SELECT 'authority_has_file_and_api_entry', a.fsa_code, 2,
       (SELECT count(*) FROM silver.fsa_file_header h WHERE h.la_code = a.fsa_code)
     + (SELECT count(*) FROM silver.fsa_authority_published p WHERE p.la_code = a.fsa_code),
       'internal'
FROM bronze.authority_scope a
UNION ALL
-- 7. Bronze integrity: stored bytes still hash to the manifest SHA-256
SELECT 'bronze_sha256_matches_manifest', NULL, count(*),
       count(*) FILTER (WHERE encode(sha256(content), 'hex') = sha256), 'manifest.json'
FROM bronze.raw_file
UNION ALL
-- 8. Geography: each in-scope authority's ONS code exists in the boundary file with the expected name
SELECT 'authority_lad_code_and_name_match_ons', NULL, count(*),
       count(*) FILTER (WHERE name_matches_ons), 'ONS LAD Dec 2024 names'
FROM silver.authority;
