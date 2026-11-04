-- Data-quality report, as views over silver. One view per question.

-- 1. Nulls by column, per authority. Uses the all-text table so an absent element (NULL)
--    and an empty element ('') are counted separately: they mean different things.
CREATE OR REPLACE VIEW dq.null_profile AS
SELECT t.file_la_code AS la_code, kv.key AS column_name,
       count(*)                                              AS records,
       count(*) FILTER (WHERE kv.value IS NULL)              AS absent,
       count(*) FILTER (WHERE kv.value IS NOT NULL AND btrim(kv.value) = '') AS blank,
       round(100.0 * count(*) FILTER (WHERE kv.value IS NULL OR btrim(kv.value) = '')
             / count(*), 1)                                  AS pct_missing
FROM silver.fsa_establishment_text t,
     jsonb_each_text(to_jsonb(t) - 'file_la_code' - 'source_file') kv
GROUP BY 1, 2;

-- Free-text fields, one row per (record, field, value). Shared by the next two checks.
CREATE OR REPLACE VIEW dq.free_text AS
SELECT e.fhrsid, e.file_la_code AS la_code, f.field, f.value
FROM silver.establishment e
CROSS JOIN LATERAL (VALUES
    ('business_name',  e.business_name),
    ('address_line_1', e.address_line_1),
    ('address_line_2', e.address_line_2),
    ('address_line_3', e.address_line_3),
    ('address_line_4', e.address_line_4),
    ('postcode',       e.postcode_raw)
) AS f(field, value)
WHERE f.value IS NOT NULL;

-- 2. Postcodes: shape first (silver.postcode_status), then existence in the ONSPD.
CREATE OR REPLACE VIEW dq.postcode_check AS
SELECT e.fhrsid, e.file_la_code AS la_code, e.postcode_raw, e.postcode,
       (e.address_line_1 IS NULL AND e.address_line_2 IS NULL
        AND e.address_line_3 IS NULL AND e.address_line_4 IS NULL) AS address_withheld,
       CASE
           WHEN e.postcode_status IN ('missing', 'invalid') THEN e.postcode_status
           WHEN o.postcode IS NULL THEN 'not_in_onspd'
           WHEN o.date_terminated IS NOT NULL THEN 'terminated'
           WHEN e.postcode_status = 'fixable_format' THEN 'fixable_format'
           ELSE 'valid'
       END AS status,
       o.lad_code AS onspd_lad_code,
       o.date_terminated
FROM silver.establishment e
LEFT JOIN silver.onspd o ON o.postcode = e.postcode;

-- 3. Special and control characters in free text.
CREATE OR REPLACE VIEW dq.text_issues AS
SELECT ft.fhrsid, ft.la_code, ft.field, k.issue, ft.value
FROM dq.free_text ft,
     unnest(dq.text_issue_kinds(ft.value)) AS k(issue);

-- 4. Likely personal data in free text (GDPR risk in a published dataset).
CREATE OR REPLACE VIEW dq.personal_data AS
SELECT ft.fhrsid, ft.la_code, ft.field, k.kind, ft.value
FROM dq.free_text ft,
     unnest(dq.pii_kinds(ft.value, ft.field)) AS k(kind);

-- 4b. The FSA withholds the address of premises that are also a private home. If the
--     business name itself is a titled person's name, the person is still identifiable.
CREATE OR REPLACE VIEW dq.withheld_address_with_personal_name AS
SELECT p.fhrsid, p.la_code, pd.value AS business_name
FROM dq.postcode_check p
JOIN dq.personal_data pd ON pd.fhrsid = p.fhrsid AND pd.field = 'business_name'
                        AND pd.kind = 'title_and_name'
WHERE p.address_withheld;

-- 5. Duplicates.
--    a) exact: same name key, address key and postcode under different FHRSIDs
--    b) the council's own business reference used for more than one FHRSID
CREATE OR REPLACE VIEW dq.duplicate_groups AS
SELECT 'exact_name_address_postcode' AS dup_type, file_la_code AS la_code,
       concat_ws(' | ', name_key, address_key, postcode) AS dup_key,
       count(*) AS records, array_agg(fhrsid ORDER BY fhrsid) AS fhrsids
FROM silver.establishment
WHERE name_key IS NOT NULL AND (address_key IS NOT NULL OR postcode IS NOT NULL)
GROUP BY file_la_code, name_key, address_key, postcode
HAVING count(*) > 1
UNION ALL
SELECT 'same_la_business_id', file_la_code, la_business_id,
       count(*), array_agg(fhrsid ORDER BY fhrsid)
FROM silver.establishment
WHERE la_business_id IS NOT NULL
GROUP BY file_la_code, la_business_id
HAVING count(*) > 1;

-- 6. Values that should come from a fixed list.
CREATE OR REPLACE VIEW dq.coded_values AS
SELECT 'rating_value' AS column_name, rating_value AS value, count(*) AS records
FROM silver.establishment GROUP BY rating_value
UNION ALL
SELECT 'business_type', business_type || ' (' || business_type_id || ')', count(*)
FROM silver.establishment GROUP BY business_type, business_type_id;
