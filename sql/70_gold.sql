-- Gold: question-led outputs.
--
-- Q1. "How many records would a council officer need to fix, and of what kind?"
--     gold.fix_queue          one row per record per issue, with the action it needs
--     gold.officer_workload   counts per authority, action and issue
--     gold.record_triage      each record's worst action -> how many records need a person
-- Q2. "Which likely duplicates should someone look at?"   gold.duplicate_review_queue
-- Q3. "How does each authority compare?"                   gold.authority_scorecard
--
-- Actions:
--   auto_fix        the pipeline can correct it safely (whitespace, postcode format,
--                   a missing point that can come from the postcode centroid)
--   officer_fix     a person must correct or supply a value
--   officer_review  a person must look and decide (possible PII, possible duplicate, location doubt)
--   by_design       expected and not an error (FSA withholds home addresses)

DROP TABLE IF EXISTS gold.fix_queue CASCADE;
CREATE TABLE gold.fix_queue AS
-- Postcodes
SELECT fhrsid, la_code, 'postcode' AS issue_group,
       CASE WHEN status = 'missing' AND address_withheld THEN 'postcode_withheld_with_address'
            ELSE 'postcode_' || status END AS issue_code,
       CASE status
           WHEN 'fixable_format' THEN 'auto_fix'
           WHEN 'missing' THEN CASE WHEN address_withheld THEN 'by_design' ELSE 'officer_fix' END
           ELSE 'officer_fix'
       END AS action
FROM dq.postcode_check WHERE status <> 'valid'
UNION ALL
-- Coordinates and boundaries. A missing point with a live ONSPD postcode can be filled
-- from the postcode centroid automatically (to ~100 m); without one, a person must geocode it.
SELECT s.fhrsid, s.la_code, 'location',
       CASE WHEN s.coord_status = 'missing' AND p.address_withheld THEN 'coordinates_withheld_with_address'
            WHEN s.coord_status = 'missing' AND o.geom_bng IS NOT NULL AND o.date_terminated IS NULL
                 THEN 'coordinates_missing_derivable_from_postcode'
            ELSE 'coordinates_' || s.coord_status END,
       CASE WHEN s.coord_status = 'missing' AND p.address_withheld THEN 'by_design'
            WHEN s.coord_status = 'missing' AND o.geom_bng IS NOT NULL AND o.date_terminated IS NULL
                 THEN 'auto_fix'
            WHEN s.coord_status = 'shared_placeholder' THEN 'officer_review'
            ELSE 'officer_fix' END
FROM dq.spatial_check s
JOIN dq.postcode_check p USING (fhrsid)
LEFT JOIN silver.onspd o ON o.postcode = p.postcode
WHERE s.coord_status <> 'ok'
UNION ALL
SELECT fhrsid, la_code, 'location', 'point_outside_claimed_la', 'officer_review'
FROM dq.spatial_check WHERE coord_status = 'ok' AND NOT inside_claimed_la
UNION ALL
SELECT fhrsid, la_code, 'location', 'postcode_belongs_to_other_la', 'officer_review'
FROM dq.spatial_check WHERE postcode_lad_code <> claimed_lad_code
UNION ALL
SELECT fhrsid, la_code, 'location', 'point_over_1km_from_postcode', 'officer_review'
FROM dq.spatial_check WHERE coord_status = 'ok' AND metres_from_postcode_centroid > 1000
UNION ALL
-- Text characters. Commas, quotes and accented letters are legitimate content
-- (handle them in the export, do not "fix" them), so they are not queued.
SELECT DISTINCT fhrsid, la_code, 'text', 'text_' || issue,
       CASE WHEN issue = 'mojibake' THEN 'officer_review' ELSE 'auto_fix' END
FROM dq.text_issues
WHERE issue NOT IN ('csv_delimiter_or_quote', 'non_ascii')
UNION ALL
-- Personal data
SELECT DISTINCT fhrsid, la_code, 'personal_data', 'pii_' || kind, 'officer_review'
FROM dq.personal_data
UNION ALL
-- Duplicates: queue the record with the older rating date (the likely stale one).
SELECT CASE WHEN coalesce(a.rating_date, '1900-01-01') <= coalesce(b.rating_date, '1900-01-01')
            THEN m.id_a ELSE m.id_b END,
       CASE WHEN coalesce(a.rating_date, '1900-01-01') <= coalesce(b.rating_date, '1900-01-01')
            THEN m.la_a ELSE m.la_b END,
       'duplicate', 'duplicate_' || m.band,
       CASE m.band WHEN 'auto_match' THEN 'officer_fix' ELSE 'officer_review' END
FROM silver.match_pair m
JOIN silver.establishment a ON a.fhrsid = m.id_a
JOIN silver.establishment b ON b.fhrsid = m.id_b
WHERE m.band <> 'no_match';

-- A record can be queued twice for the same issue via two duplicate pairs; keep one.
DROP TABLE IF EXISTS gold.fix_queue_distinct CASCADE;
CREATE TABLE gold.fix_queue_distinct AS
SELECT DISTINCT fhrsid, la_code, issue_group, issue_code, action FROM gold.fix_queue;
DROP TABLE gold.fix_queue;
ALTER TABLE gold.fix_queue_distinct RENAME TO fix_queue;

CREATE OR REPLACE VIEW gold.officer_workload AS
SELECT q.la_code, a.name AS authority, q.action, q.issue_group, q.issue_code,
       count(*) AS records
FROM gold.fix_queue q JOIN silver.authority a ON a.fsa_code = q.la_code
GROUP BY 1, 2, 3, 4, 5;

-- Each record classified by the most demanding action it needs.
DROP TABLE IF EXISTS gold.record_triage CASCADE;
CREATE TABLE gold.record_triage AS
SELECT e.fhrsid, e.file_la_code AS la_code,
       CASE
           WHEN bool_or(q.action = 'officer_fix')    THEN '1_officer_fix'
           WHEN bool_or(q.action = 'officer_review') THEN '2_officer_review'
           WHEN bool_or(q.action = 'auto_fix')       THEN '3_auto_fix_only'
           ELSE '4_no_action'
       END AS triage,
       count(q.issue_code) FILTER (WHERE q.action <> 'by_design') AS issues
FROM silver.establishment e
LEFT JOIN gold.fix_queue q ON q.fhrsid = e.fhrsid
GROUP BY e.fhrsid, e.file_la_code;

DROP TABLE IF EXISTS gold.duplicate_review_queue CASCADE;
CREATE TABLE gold.duplicate_review_queue AS
SELECT * FROM dq.match_pair_detail WHERE band IN ('auto_match', 'needs_review')
ORDER BY band, name_score DESC, addr_sim DESC NULLS LAST;

DROP TABLE IF EXISTS gold.authority_scorecard CASCADE;
CREATE TABLE gold.authority_scorecard AS
SELECT a.fsa_code AS la_code, a.name AS authority,
       count(*) AS records,
       count(*) FILTER (WHERE t.triage = '1_officer_fix')    AS officer_fix,
       count(*) FILTER (WHERE t.triage = '2_officer_review') AS officer_review,
       count(*) FILTER (WHERE t.triage = '3_auto_fix_only')  AS auto_fix_only,
       count(*) FILTER (WHERE t.triage = '4_no_action')      AS no_action,
       round(100.0 * count(*) FILTER (WHERE t.triage IN ('1_officer_fix', '2_officer_review'))
             / count(*), 1) AS pct_needing_a_person
FROM silver.authority a
JOIN gold.record_triage t ON t.la_code = a.fsa_code
GROUP BY a.fsa_code, a.name;
