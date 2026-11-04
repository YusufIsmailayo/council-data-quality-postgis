-- Fuzzy matching: likely duplicate establishments.
--
-- 1. Blocking: only compare records that share a normalised postcode, or whose
--    coordinates are within 50 m (ignoring placeholder points). Comparing all
--    pairs would be ~38 million comparisons and mostly noise.
-- 2. Scoring: name_score = best of pg_trgm similarity and normalised Levenshtein on the
--    name key; address similarity on the address key; distance in metres; whether the
--    numbers in name and address agree; whether the business type is the same.
-- 3. Banding: silver.match_band() -> auto_match / needs_review / no_match.

DROP TABLE IF EXISTS silver.match_pair CASCADE;
CREATE TABLE silver.match_pair AS
WITH usable AS (
    SELECT e.* FROM silver.establishment e
    JOIN dq.spatial_check s USING (fhrsid)
    WHERE e.name_key IS NOT NULL
),
blocked AS (
    SELECT a.fhrsid AS id_a, b.fhrsid AS id_b
    FROM usable a JOIN usable b ON a.postcode = b.postcode AND a.fhrsid < b.fhrsid
    UNION
    SELECT a.fhrsid, b.fhrsid
    FROM usable a
    JOIN dq.spatial_check sa ON sa.fhrsid = a.fhrsid AND sa.coord_status = 'ok'
    JOIN usable b ON ST_DWithin(a.geom_bng, b.geom_bng, 50) AND a.fhrsid < b.fhrsid
    JOIN dq.spatial_check sb ON sb.fhrsid = b.fhrsid AND sb.coord_status = 'ok'
),
scored AS (
    SELECT p.id_a, p.id_b,
           a.file_la_code AS la_a, b.file_la_code AS la_b,
           similarity(a.name_key, b.name_key) AS name_trgm,
           (1 - levenshtein(left(a.name_key, 255), left(b.name_key, 255))::real
                / greatest(length(a.name_key), length(b.name_key)))::real AS name_lev,
           similarity(a.address_key, b.address_key) AS addr_sim,
           coalesce(a.postcode = b.postcode, false) AS same_postcode,
           silver.number_tokens(a.name_key) = silver.number_tokens(b.name_key)
             AND silver.number_tokens(a.address_key) = silver.number_tokens(b.address_key) AS numbers_agree,
           a.business_type_id IS NOT DISTINCT FROM b.business_type_id AS same_type,
           CASE WHEN sa.coord_status = 'ok' AND sb.coord_status = 'ok'
                THEN ST_Distance(a.geom_bng, b.geom_bng) END AS dist_m
    FROM blocked p
    JOIN usable a ON a.fhrsid = p.id_a
    JOIN usable b ON b.fhrsid = p.id_b
    JOIN dq.spatial_check sa ON sa.fhrsid = p.id_a
    JOIN dq.spatial_check sb ON sb.fhrsid = p.id_b
)
SELECT s.*,
       greatest(name_trgm, name_lev) AS name_score,
       silver.match_band(name_trgm, greatest(name_trgm, name_lev), addr_sim, same_postcode, dist_m,
                         numbers_agree, same_type) AS band
FROM scored s;

CREATE OR REPLACE VIEW dq.match_band_summary AS
SELECT band,
       count(*) AS pairs,
       (SELECT count(DISTINCT id) FROM silver.match_pair m2,
               LATERAL (VALUES (m2.id_a), (m2.id_b)) v(id)
         WHERE m2.band = m.band) AS records_involved,
       count(*) FILTER (WHERE la_a <> la_b) AS cross_authority_pairs
FROM silver.match_pair m
GROUP BY band;

-- Pairs with both sides' names and addresses, for review.
CREATE OR REPLACE VIEW dq.match_pair_detail AS
SELECT m.band, round(m.name_trgm::numeric, 2) AS name_trgm, round(m.name_score::numeric, 2) AS name_score,
       round(m.addr_sim::numeric, 2) AS addr_sim, m.same_postcode,
       round(m.dist_m::numeric, 0) AS dist_m, m.numbers_agree, m.same_type,
       m.id_a, a.business_name AS name_a, a.business_type AS type_a,
       concat_ws(', ', a.address_line_1, a.address_line_2, a.address_line_3, a.postcode) AS address_a,
       a.rating_date AS rating_date_a,
       m.id_b, b.business_name AS name_b, b.business_type AS type_b,
       concat_ws(', ', b.address_line_1, b.address_line_2, b.address_line_3, b.postcode) AS address_b,
       b.rating_date AS rating_date_b,
       m.la_a, m.la_b
FROM silver.match_pair m
JOIN silver.establishment a ON a.fhrsid = m.id_a
JOIN silver.establishment b ON b.fhrsid = m.id_b;
