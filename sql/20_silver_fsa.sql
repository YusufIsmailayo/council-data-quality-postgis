-- Silver: parse the FHRS XML files in SQL (XMLTABLE) into typed tables.
-- Rebuilt from bronze on every run.

DROP TABLE IF EXISTS silver.fsa_file_header CASCADE;
CREATE TABLE silver.fsa_file_header AS
SELECT f.path, f.la_code,
       silver.try_date(h.extract_date) AS extract_date,
       silver.try_int(h.item_count)    AS item_count,
       h.return_code,
       -- independent count of records, by text search rather than the XML parser
       (length(convert_from(f.content, 'UTF8'))
        - length(replace(convert_from(f.content, 'UTF8'), '<EstablishmentDetail>', '')))
        / length('<EstablishmentDetail>') AS detail_tag_count
FROM bronze.raw_file f,
     XMLTABLE('/FHRSEstablishment/Header'
              PASSING xmlparse(DOCUMENT convert_from(f.content, 'UTF8'))
              COLUMNS extract_date text PATH 'ExtractDate',
                      item_count   text PATH 'ItemCount',
                      return_code  text PATH 'ReturnCode') h
WHERE f.kind = 'fsa_establishments';

-- Step 1: every field as text, exactly as in the file. XMLTABLE gives NULL for an absent
-- element and '' for an empty one; both are kept so the null profile can tell them apart.
DROP TABLE IF EXISTS silver.fsa_establishment_text CASCADE;
CREATE TABLE silver.fsa_establishment_text AS
SELECT f.la_code AS file_la_code, f.path AS source_file, x.*
FROM bronze.raw_file f,
     XMLTABLE('/FHRSEstablishment/EstablishmentCollection/EstablishmentDetail'
              PASSING xmlparse(DOCUMENT convert_from(f.content, 'UTF8'))
              COLUMNS
                  fhrsid                   text PATH 'FHRSID',
                  la_business_id           text PATH 'LocalAuthorityBusinessID',
                  business_name            text PATH 'BusinessName',
                  business_type            text PATH 'BusinessType',
                  business_type_id         text PATH 'BusinessTypeID',
                  address_line_1           text PATH 'AddressLine1',
                  address_line_2           text PATH 'AddressLine2',
                  address_line_3           text PATH 'AddressLine3',
                  address_line_4           text PATH 'AddressLine4',
                  postcode                 text PATH 'PostCode',
                  rating_value             text PATH 'RatingValue',
                  rating_key               text PATH 'RatingKey',
                  rating_date              text PATH 'RatingDate',
                  la_code                  text PATH 'LocalAuthorityCode',
                  la_name                  text PATH 'LocalAuthorityName',
                  score_hygiene            text PATH 'Scores/Hygiene',
                  score_structural         text PATH 'Scores/Structural',
                  score_confidence         text PATH 'Scores/ConfidenceInManagement',
                  scheme_type              text PATH 'SchemeType',
                  new_rating_pending       text PATH 'NewRatingPending',
                  right_to_reply           text PATH 'RightToReply',
                  longitude                text PATH 'Geocode/Longitude',
                  latitude                 text PATH 'Geocode/Latitude') x
WHERE f.kind = 'fsa_establishments';

-- Step 2: typed table. Free text keeps its original value; normalised keys sit alongside.
DROP TABLE IF EXISTS silver.establishment CASCADE;
CREATE TABLE silver.establishment AS
SELECT
    silver.try_int(fhrsid)                 AS fhrsid,
    file_la_code,
    silver.try_int(la_code)::text          AS la_code,
    la_name,
    nullif(la_business_id, '')             AS la_business_id,
    business_name,
    business_type,
    silver.try_int(business_type_id)       AS business_type_id,
    nullif(address_line_1, '')             AS address_line_1,
    nullif(address_line_2, '')             AS address_line_2,
    nullif(address_line_3, '')             AS address_line_3,
    nullif(address_line_4, '')             AS address_line_4,
    postcode                               AS postcode_raw,
    silver.norm_postcode(postcode)         AS postcode,
    silver.postcode_status(postcode)       AS postcode_status,
    rating_value,
    silver.try_date(rating_date)           AS rating_date,
    silver.try_int(score_hygiene)          AS score_hygiene,
    silver.try_int(score_structural)       AS score_structural,
    silver.try_int(score_confidence)       AS score_confidence,
    scheme_type,
    new_rating_pending = 'True'            AS new_rating_pending,
    silver.try_numeric(longitude)::double precision AS longitude,
    silver.try_numeric(latitude)::double precision  AS latitude,
    silver.norm_name(business_name)        AS name_key,
    silver.norm_address(nullif(address_line_1, ''), nullif(address_line_2, ''),
                        nullif(address_line_3, ''), nullif(address_line_4, '')) AS address_key,
    source_file
FROM silver.fsa_establishment_text;

ALTER TABLE silver.establishment
    ADD COLUMN geom geometry(Point, 4326),
    ADD COLUMN geom_bng geometry(Point, 27700);

UPDATE silver.establishment
SET geom = ST_SetSRID(ST_MakePoint(longitude, latitude), 4326),
    geom_bng = CASE WHEN longitude BETWEEN -9 AND 2.5 AND latitude BETWEEN 49 AND 61
                    THEN ST_Transform(ST_SetSRID(ST_MakePoint(longitude, latitude), 4326), 27700) END
WHERE longitude IS NOT NULL AND latitude IS NOT NULL;

CREATE INDEX ON silver.establishment (fhrsid);
CREATE INDEX ON silver.establishment (postcode);
CREATE INDEX ON silver.establishment USING gist (geom_bng);
CREATE INDEX ON silver.establishment USING gin (name_key gin_trgm_ops);
ANALYZE silver.establishment;

-- What the FSA API says each authority publishes (from the authorities.json snapshot).
DROP TABLE IF EXISTS silver.fsa_authority_published CASCADE;
CREATE TABLE silver.fsa_authority_published AS
SELECT a->>'LocalAuthorityIdCode'        AS la_code,
       a->>'Name'                        AS fsa_name,
       (a->>'EstablishmentCount')::int   AS establishment_count,
       (a->>'LastPublishedDate')::timestamp AS last_published
FROM bronze.raw_file f,
     jsonb_array_elements(convert_from(f.content, 'UTF8')::jsonb -> 'authorities') a
WHERE f.kind = 'fsa_authorities'
  AND a->>'LocalAuthorityIdCode' IN (SELECT fsa_code FROM bronze.authority_scope);
