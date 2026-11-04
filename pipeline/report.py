"""Write reports/findings.md and the findings block in README.md from the database.

Every number in either file comes from a query in this module; nothing is typed in.
Names shown as examples are masked when the personal-data check flags them.

    python -m pipeline.report
"""
import re

import psycopg

from pipeline import config

START, END = "<!-- FINDINGS:START -->", "<!-- FINDINGS:END -->"


def q(conn, sql):
    with conn.cursor() as cur:
        cur.execute(sql)
        return [d.name for d in cur.description], cur.fetchall()


def scalar(conn, sql):
    return q(conn, sql)[1][0][0]


def table(cols, rows):
    def fmt(v):
        if v is None:
            return ""
        if isinstance(v, bool):
            return "yes" if v else "no"
        if isinstance(v, int):
            return f"{v:,}"
        return str(v).replace("|", "\\|")
    out = ["| " + " | ".join(cols) + " |", "|" + "---|" * len(cols)]
    out += ["| " + " | ".join(fmt(v) for v in r) + " |" for r in rows]
    return "\n".join(out)


# Masks a value flagged as personal data: keeps a leading title, reduces every other
# word to its initial and every number to "#".
MASK = """(coalesce(substring({col} from '^((?:Mr|Mrs|Ms|Miss|Mx|Dr|C/o)\\.?\\s+)'), '')
          || regexp_replace(regexp_replace(
                 regexp_replace({col}, '^(Mr|Mrs|Ms|Miss|Mx|Dr|C/o)\\.?\\s+', ''),
                 '([A-Za-z])[A-Za-z''’.-]*', '\\1.', 'g'),
             '[0-9]+', '#', 'g'))"""


def headline(conn):
    """The README findings block: one table of headline numbers."""
    def n(sql):
        return scalar(conn, sql)

    def several(*sqls):
        return " / ".join(f"{n(x):,}" for x in sqls)

    def pc(status):
        return f"SELECT count(*) FROM dq.postcode_check WHERE status = '{status}'"

    def kind(table_, col, value):
        return f"SELECT count(*) FROM {table_} WHERE {col} = '{value}'"

    total = n("SELECT count(*) FROM silver.establishment")
    rows = [
        ("Establishment records loaded (5 authorities)", total),
        ("Reconciliation checks run / passed",
         several("SELECT count(*) FROM dq.reconciliation",
                 "SELECT count(*) FROM dq.reconciliation WHERE expected = actual")),
        ("Records with address withheld by the FSA (private home), by design",
         n("SELECT count(*) FROM dq.postcode_check WHERE address_withheld")),
        ("Records with an address but no postcode",
         n("SELECT count(*) FROM dq.postcode_check WHERE status = 'missing' AND NOT address_withheld")),
        ("Postcodes invalid in shape / valid shape but not in ONSPD / terminated",
         several(pc("invalid"), pc("not_in_onspd"), pc("terminated"))),
        ("Records with an address but no coordinates",
         n("""SELECT count(*) FROM dq.spatial_check s JOIN dq.postcode_check p USING (fhrsid)
              WHERE s.coord_status = 'missing' AND NOT p.address_withheld""")),
        ("... of which a centroid can be filled from a live ONSPD postcode",
         n("SELECT count(*) FROM gold.fix_queue WHERE issue_code = 'coordinates_missing_derivable_from_postcode'")),
        ("Points at (0,0) or outside the UK",
         n("SELECT count(*) FROM dq.spatial_check WHERE coord_status IN ('zero_placeholder', 'outside_uk')")),
        ("Points outside the authority that holds the record",
         n("SELECT count(*) FROM dq.spatial_check WHERE coord_status = 'ok' AND NOT inside_claimed_la")),
        ("... of which more than 1 km outside",
         n("SELECT count(*) FROM dq.spatial_check WHERE coord_status = 'ok' AND metres_outside_claimed_la > 1000")),
        ("Largest distance outside the claimed authority (km)",
         n("SELECT round(max(metres_outside_claimed_la) / 1000, 1) FROM dq.spatial_check")),
        ("Free-text values with likely personal data (titled name, initials + surname, care-of address)",
         n("SELECT count(*) FROM dq.personal_data")),
        ("... address withheld but business name is a titled person's name",
         n("SELECT count(*) FROM dq.withheld_address_with_personal_name")),
        ("Phone numbers / email addresses found in free text",
         several(kind("dq.personal_data", "kind", "phone_number"),
                 kind("dq.personal_data", "kind", "email_address"))),
        ("Free-text values containing a comma or double quote (breaks naive CSV)",
         n("SELECT count(*) FROM dq.text_issues WHERE issue = 'csv_delimiter_or_quote'")),
        ("Values with curly quotes, accents or dashes (non-ASCII)",
         n("SELECT count(*) FROM dq.text_issues WHERE issue = 'non_ascii'")),
        ("Control characters / line breaks in free text",
         several(kind("dq.text_issues", "issue", "control_character"),
                 kind("dq.text_issues", "issue", "line_break_or_tab"))),
        ("Fuzzy-match candidate pairs compared (after blocking)", n("SELECT count(*) FROM silver.match_pair")),
        ("... auto-match / needs review / no match",
         several(*(kind("silver.match_pair", "band", b)
                   for b in ("auto_match", "needs_review", "no_match")))),
        ("Records needing an officer to fix", n("SELECT count(*) FROM gold.record_triage WHERE triage = '1_officer_fix'")),
        ("Records needing an officer to review", n("SELECT count(*) FROM gold.record_triage WHERE triage = '2_officer_review'")),
        ("Records the pipeline can fix without a person", n("SELECT count(*) FROM gold.record_triage WHERE triage = '3_auto_fix_only'")),
        ("Records needing no action", n("SELECT count(*) FROM gold.record_triage WHERE triage = '4_no_action'")),
    ]
    extract = q(conn, "SELECT min(extract_date), max(extract_date) FROM silver.fsa_file_header")[1][0]
    lines = [
        f"_Generated by `python -m pipeline.report` from FSA extracts dated {extract[0]} to {extract[1]}. "
        "Full detail: [reports/findings.md](reports/findings.md)._",
        "",
        table(["Finding", "Count"], rows),
        "",
        "**Per authority: what each record needs** (each record counted once, at its most demanding action)",
        "",
        table(*q(conn, """SELECT authority AS "Authority", records AS "Records",
                                 officer_fix AS "Officer fix", officer_review AS "Officer review",
                                 auto_fix_only AS "Auto-fix only", no_action AS "No action",
                                 pct_needing_a_person AS "% needing a person"
                          FROM gold.authority_scorecard ORDER BY records DESC""")),
    ]
    return "\n".join(lines)


def findings(conn):
    s = ["# Findings", "",
         "Generated by `python -m pipeline.report`. Every figure below is a query result.", ""]

    s += ["## 1. Reconciliation to published figures", "",
          table(*q(conn, """SELECT a.name AS authority, h.extract_date,
                                   h.item_count AS file_item_count,
                                   p.establishment_count AS api_establishment_count,
                                   count(e.*) AS rows_loaded,
                                   CASE WHEN count(e.*) = h.item_count AND count(e.*) = p.establishment_count
                                        THEN 'PASS' ELSE 'FAIL' END AS result
                            FROM silver.authority a
                            JOIN silver.fsa_file_header h ON h.la_code = a.fsa_code
                            JOIN silver.fsa_authority_published p ON p.la_code = a.fsa_code
                            LEFT JOIN silver.establishment e ON e.file_la_code = a.fsa_code
                            GROUP BY 1, 2, 3, 4 ORDER BY 1""")), "",
          "All checks (the gate fails the run if any row does not match):", "",
          table(*q(conn, """SELECT check_name, count(*) AS rows_checked,
                                   count(*) FILTER (WHERE expected = actual) AS passed
                            FROM dq.reconciliation GROUP BY 1 ORDER BY 1""")), ""]

    s += ["## 2. Officer workload: what needs fixing, and of what kind", "",
          "One row per issue type; a record can appear under more than one issue.", "",
          table(*q(conn, """SELECT action, issue_code,
                                   sum(records) AS all_five,
                                   sum(records) FILTER (WHERE la_code = '900') AS telford_wrekin,
                                   sum(records) FILTER (WHERE la_code = '708') AS shropshire,
                                   sum(records) FILTER (WHERE la_code = '436') AS wolverhampton,
                                   sum(records) FILTER (WHERE la_code = '292') AS stafford,
                                   sum(records) FILTER (WHERE la_code = '291') AS south_staffs
                            FROM gold.officer_workload GROUP BY 1, 2
                            ORDER BY CASE action WHEN 'officer_fix' THEN 1 WHEN 'officer_review' THEN 2
                                                 WHEN 'auto_fix' THEN 3 ELSE 4 END, 3 DESC""")), ""]

    s += ["## 3. Missing values (columns with any missing, all authorities)", "",
          "`absent` = element not in the XML at all; `blank` = element present but empty.", "",
          table(*q(conn, """SELECT column_name, sum(records) AS records, sum(absent) AS absent,
                                   sum(blank) AS blank,
                                   round(100.0 * sum(absent + blank) / sum(records), 1) AS pct_missing
                            FROM dq.null_profile GROUP BY 1 HAVING sum(absent + blank) > 0
                            ORDER BY 5 DESC, 1""")), ""]

    s += ["## 4. Postcodes", "",
          table(*q(conn, """SELECT status, address_withheld, count(*) AS records
                            FROM dq.postcode_check GROUP BY 1, 2 ORDER BY 3 DESC""")), ""]

    s += ["## 5. Special and control characters in free text", "",
          table(*q(conn, """SELECT issue, field, count(*) AS values_affected
                            FROM dq.text_issues GROUP BY 1, 2 ORDER BY 3 DESC""")), "",
          "Which non-ASCII characters:", "",
          table(*q(conn, """SELECT c AS character, 'U+' || upper(lpad(to_hex(ascii(c)), 4, '0')) AS code_point,
                                   count(*) AS occurrences
                            FROM dq.text_issues t, regexp_split_to_table(t.value, '') c
                            WHERE t.issue = 'non_ascii' AND c !~ '[\\x01-\\x7E£]'
                            GROUP BY 1, 2 ORDER BY 3 DESC""")), ""]

    s += ["## 6. Likely personal data in free text", "",
          table(*q(conn, """SELECT kind, field, count(*) AS values_flagged
                            FROM dq.personal_data GROUP BY 1, 2 ORDER BY 3 DESC""")), "",
          "Examples (masked to title and initials):", "",
          table(*q(conn, f"""SELECT kind, field, {MASK.format(col='value')} AS masked_value
                             FROM dq.personal_data ORDER BY kind, fhrsid""")), ""]

    s += ["## 7. Spatial checks", "",
          table(*q(conn, """SELECT a.name AS authority, s.records, s.no_coordinates, s.zero_placeholder,
                                   s.outside_uk, s.shared_placeholder, s.outside_claimed_la,
                                   s.postcode_in_other_la, s.over_1km_from_postcode
                            FROM dq.spatial_summary s JOIN silver.authority a ON a.fsa_code = s.la_code
                            ORDER BY s.records DESC""")), "",
          "Supplied coordinate vs ONSPD postcode centroid (records with a usable point and postcode):", "",
          table(*q(conn, """SELECT CASE WHEN metres_from_postcode_centroid <= 10 THEN '1. up to 10 m'
                                        WHEN metres_from_postcode_centroid <= 100 THEN '2. 10 m to 100 m'
                                        WHEN metres_from_postcode_centroid <= 1000 THEN '3. 100 m to 1 km'
                                        ELSE '4. over 1 km' END AS distance, count(*) AS records
                            FROM dq.spatial_check
                            WHERE coord_status = 'ok' AND metres_from_postcode_centroid IS NOT NULL
                            GROUP BY 1 ORDER BY 1""")), "",
          "Points outside the authority that holds the record:", "",
          table(*q(conn, """SELECT a.name AS held_by, coalesce(s.actual_lad_name, '(outside study area)') AS point_falls_in,
                                   s.metres_outside_claimed_la AS metres_outside,
                                   left(e.postcode, strpos(e.postcode, ' ') - 1) AS postcode_district,
                                   s.metres_from_postcode_centroid
                            FROM dq.spatial_check s
                            JOIN silver.establishment e USING (fhrsid)
                            JOIN silver.authority a ON a.fsa_code = s.la_code
                            WHERE s.coord_status = 'ok' AND NOT s.inside_claimed_la
                            ORDER BY s.metres_outside_claimed_la DESC""")), ""]

    s += ["## 8. Fuzzy matching (likely duplicate establishments)", "",
          table(*q(conn, "SELECT * FROM dq.match_band_summary ORDER BY pairs")), "",
          "Auto-match pairs:", "",
          table(*q(conn, """SELECT name_trgm, addr_sim, same_postcode, dist_m, name_a, address_a,
                                   name_b, address_b
                            FROM dq.match_pair_detail WHERE band = 'auto_match'
                            ORDER BY name_a, id_a""")), "",
          "Needs-review examples: the ten highest-scoring pairs, and why they are not auto-matched "
          "(records flagged for personal data are left out):", "",
          table(*q(conn, """SELECT name_trgm, addr_sim, numbers_agree, same_type, name_a, address_a,
                                   name_b, address_b
                            FROM dq.match_pair_detail d
                            WHERE band = 'needs_review'
                              AND NOT EXISTS (SELECT 1 FROM dq.personal_data p WHERE p.fhrsid IN (d.id_a, d.id_b))
                            ORDER BY name_score DESC, addr_sim DESC NULLS LAST, id_a, id_b LIMIT 10""")), "",
          "Exact duplicates (same name key, address key and postcode) and reused council references:", "",
          table(*q(conn, """SELECT dup_type, count(*) AS groups, sum(records) AS records
                            FROM dq.duplicate_groups GROUP BY 1 ORDER BY 1""")), ""]

    s += ["## 9. Coded values", "",
          table(*q(conn, """SELECT value AS rating_value, records FROM dq.coded_values
                            WHERE column_name = 'rating_value' ORDER BY records DESC""")), ""]
    return "\n".join(s)


def render_readme(conn):
    readme = (config.ROOT / "README.md").read_text()
    block = f"{START}\n{headline(conn)}\n{END}"
    return re.sub(re.escape(START) + ".*?" + re.escape(END), lambda _m: block, readme, flags=re.S)


def main(conn=None):
    own = conn is None
    conn = conn or psycopg.connect(config.DATABASE_URL)
    try:
        config.REPORTS_DIR.mkdir(exist_ok=True)
        (config.REPORTS_DIR / "findings.md").write_text(findings(conn) + "\n")
        readme_path = config.ROOT / "README.md"
        if readme_path.exists():
            readme_path.write_text(render_readme(conn))
        print("Wrote reports/findings.md and the README findings block")
    finally:
        if own:
            conn.close()


if __name__ == "__main__":
    main()
