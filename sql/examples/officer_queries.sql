-- Queries I'd hand to a council officer. Run after `python -m pipeline.run`.
-- Change the authority code in the first line of each query: 900 Telford & Wrekin,
-- 708 Shropshire, 436 Wolverhampton, 291 South Staffordshire, 292 Stafford.

-- 1. My fix queue: every record that needs a person, with what's wrong.
SELECT q.action, q.issue_code, e.fhrsid, e.business_name,
       concat_ws(', ', e.address_line_1, e.address_line_2, e.address_line_3) AS address,
       e.postcode_raw
FROM gold.fix_queue q
JOIN silver.establishment e USING (fhrsid)
WHERE q.la_code = '900'
  AND q.action IN ('officer_fix', 'officer_review')
ORDER BY q.action, q.issue_code, e.business_name;

-- 2. Possible duplicates to look at, best candidates first.
SELECT band, name_score, addr_sim, numbers_agree, same_type,
       id_a, name_a, address_a, rating_date_a,
       id_b, name_b, address_b, rating_date_b
FROM gold.duplicate_review_queue
WHERE '900' IN (la_a, la_b)
ORDER BY band, name_score DESC;

-- 3. Records whose point is outside our boundary, and where it actually falls.
SELECT s.fhrsid, e.business_name, e.postcode, s.actual_lad_name,
       s.metres_outside_claimed_la, s.metres_from_postcode_centroid
FROM dq.spatial_check s
JOIN silver.establishment e USING (fhrsid)
WHERE s.la_code = '900' AND s.coord_status = 'ok' AND NOT s.inside_claimed_la
ORDER BY s.metres_outside_claimed_la DESC;

-- 4. One-line summary for the authority.
SELECT * FROM gold.authority_scorecard WHERE la_code = '900';
