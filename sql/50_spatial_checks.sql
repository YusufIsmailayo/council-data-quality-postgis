-- Spatial checks (PostGIS). Distances in metres on British National Grid (EPSG:27700).

-- Coordinates shared by many records with different postcodes are not real locations
-- (a default point, a town centre, the council offices). Threshold: one point used by
-- records in at least 3 different postcodes.
DROP TABLE IF EXISTS silver.shared_point CASCADE;
CREATE TABLE silver.shared_point AS
SELECT geom_bng, count(*) AS records, count(DISTINCT postcode) AS distinct_postcodes
FROM silver.establishment
WHERE geom_bng IS NOT NULL
GROUP BY geom_bng
HAVING count(DISTINCT postcode) >= 3;

DROP TABLE IF EXISTS dq.spatial_check CASCADE;
CREATE TABLE dq.spatial_check AS
SELECT
    e.fhrsid,
    e.file_la_code AS la_code,
    a.lad_code     AS claimed_lad_code,
    CASE
        WHEN e.longitude IS NULL OR e.latitude IS NULL THEN 'missing'
        WHEN e.longitude = 0 OR e.latitude = 0         THEN 'zero_placeholder'
        WHEN e.geom_bng IS NULL                        THEN 'outside_uk'
        WHEN sp.geom_bng IS NOT NULL                   THEN 'shared_placeholder'
        ELSE 'ok'
    END AS coord_status,
    ST_Covers(cb.geom_bng, e.geom_bng)            AS inside_claimed_la,
    actual.lad_code                                AS actual_lad_code,
    actual.lad_name                                AS actual_lad_name,
    CASE WHEN NOT ST_Covers(cb.geom_bng, e.geom_bng)
         THEN round(ST_Distance(cb.geom_bng, e.geom_bng)::numeric, 0) END AS metres_outside_claimed_la,
    o.lad_code                                     AS postcode_lad_code,
    round(ST_Distance(e.geom_bng, o.geom_bng)::numeric, 0) AS metres_from_postcode_centroid
FROM silver.establishment e
JOIN silver.authority a ON a.fsa_code = e.file_la_code
LEFT JOIN silver.lad_boundary cb ON cb.lad_code = a.lad_code
LEFT JOIN silver.shared_point sp ON sp.geom_bng = e.geom_bng
LEFT JOIN silver.onspd o ON o.postcode = e.postcode
LEFT JOIN LATERAL (
    SELECT b.lad_code, b.lad_name FROM silver.lad_boundary b
    WHERE ST_Covers(b.geom_bng, e.geom_bng) LIMIT 1
) actual ON true;

ALTER TABLE dq.spatial_check ADD PRIMARY KEY (fhrsid);

-- Summary for the README: one row per authority.
CREATE OR REPLACE VIEW dq.spatial_summary AS
SELECT la_code,
       count(*)                                                     AS records,
       count(*) FILTER (WHERE coord_status = 'missing')             AS no_coordinates,
       count(*) FILTER (WHERE coord_status = 'zero_placeholder')    AS zero_placeholder,
       count(*) FILTER (WHERE coord_status = 'outside_uk')          AS outside_uk,
       count(*) FILTER (WHERE coord_status = 'shared_placeholder')  AS shared_placeholder,
       count(*) FILTER (WHERE coord_status = 'ok' AND NOT inside_claimed_la) AS outside_claimed_la,
       count(*) FILTER (WHERE postcode_lad_code IS NOT NULL
                          AND postcode_lad_code <> claimed_lad_code) AS postcode_in_other_la,
       count(*) FILTER (WHERE metres_from_postcode_centroid > 1000)  AS over_1km_from_postcode
FROM dq.spatial_check
GROUP BY la_code;
