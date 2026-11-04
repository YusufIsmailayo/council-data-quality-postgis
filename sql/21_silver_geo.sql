-- Silver: ONS geography. LAD boundaries from GeoJSON, postcode centroids from ONSPD.

DROP TABLE IF EXISTS silver.lad_boundary CASCADE;
CREATE TABLE silver.lad_boundary AS
SELECT feat->'properties'->>'LAD24CD' AS lad_code,
       feat->'properties'->>'LAD24NM' AS lad_name,
       ST_Multi(ST_MakeValid(ST_Transform(
           ST_SetSRID(ST_GeomFromGeoJSON(feat->>'geometry'), 4326), 27700)))::geometry(MultiPolygon, 27700) AS geom_bng
FROM bronze.raw_file f,
     jsonb_array_elements(convert_from(f.content, 'UTF8')::jsonb -> 'features') feat
WHERE f.kind = 'ons_lad_boundaries';
CREATE INDEX ON silver.lad_boundary USING gist (geom_bng);
ANALYZE silver.lad_boundary;

-- In-scope authorities with their ONS boundary. The name check guards the hand-made
-- FSA-code -> LAD-code mapping in pipeline/config.py.
DROP TABLE IF EXISTS silver.authority CASCADE;
CREATE TABLE silver.authority AS
SELECT s.fsa_code, s.name, s.lad_code, b.lad_name,
       b.lad_name IS NOT NULL AND lower(b.lad_name) = lower(s.name) AS name_matches_ons
FROM bronze.authority_scope s
LEFT JOIN silver.lad_boundary b USING (lad_code);

-- ONSPD: one row per postcode. ONSPD marks "no grid reference" with lat 99.999999 and
-- empty eastings, so those get no point.
DROP TABLE IF EXISTS silver.onspd CASCADE;
CREATE TABLE silver.onspd AS
SELECT DISTINCT ON (a->>'PCDS')
       a->>'PCDS'                        AS postcode,
       nullif(a->>'DOINTR', '')          AS date_introduced,
       nullif(a->>'DOTERM', '')          AS date_terminated,
       a->>'LAD26CD'                     AS lad_code,
       (a->>'USRTYPIND')::int            AS user_type,   -- 0 small user, 1 large user
       CASE WHEN nullif(a->>'EAST1M', '') IS NOT NULL AND (a->>'LAT')::numeric < 99
            THEN ST_SetSRID(ST_MakePoint((a->>'EAST1M')::float8, (a->>'NORTH1M')::float8), 27700)
       END::geometry(Point, 27700)       AS geom_bng
FROM bronze.raw_file f,
     jsonb_array_elements(convert_from(f.content, 'UTF8')::jsonb -> 'features') feat,
     LATERAL (SELECT feat->'attributes' AS a) x
WHERE f.kind = 'onspd_batch'
ORDER BY a->>'PCDS', nullif(a->>'DOTERM', '') NULLS FIRST;
ALTER TABLE silver.onspd ADD PRIMARY KEY (postcode);
