"""Commas, quotes and line breaks in free text break naive CSV handling. These tests
show that the records the DQ check flags really would break a naive split, and that
PostgreSQL's COPY ... CSV round-trips them intact."""
import csv
import io

import pytest


@pytest.fixture
def awkward(loaded):
    loaded.execute("""SELECT DISTINCT e.fhrsid, e.business_name, e.address_line_1
                      FROM silver.establishment e
                      JOIN dq.text_issues t USING (fhrsid)
                      WHERE t.issue IN ('csv_delimiter_or_quote', 'line_break_or_tab')
                        AND t.field IN ('business_name', 'address_line_1')""")
    rows = loaded.fetchall()
    if not rows:
        pytest.skip("no CSV-awkward values in this extract")
    return rows


def _copy_out(cur):
    buf = io.StringIO()
    with cur.copy("""COPY (SELECT DISTINCT e.fhrsid, e.business_name, e.address_line_1
                           FROM silver.establishment e JOIN dq.text_issues t USING (fhrsid)
                           WHERE t.issue IN ('csv_delimiter_or_quote', 'line_break_or_tab')
                             AND t.field IN ('business_name', 'address_line_1'))
                     TO STDOUT WITH (FORMAT csv, HEADER)""") as cp:
        for chunk in cp:
            buf.write(bytes(chunk).decode("utf-8"))
    return buf.getvalue()


def test_naive_split_breaks(loaded, awkward):
    text = _copy_out(loaded)
    data_lines = text.splitlines()[1:]
    wrong = [ln for ln in data_lines if len(ln.split(",")) != 3]
    assert wrong, "expected at least one line a naive split(',') gets wrong"


def test_copy_csv_round_trips(loaded, awkward):
    parsed = list(csv.reader(io.StringIO(_copy_out(loaded))))[1:]
    got = {(int(r[0]), r[1] or None, r[2] or None) for r in parsed}
    assert got == set(awkward)
