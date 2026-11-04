"""The reconciliation gate must pass on the real load and must fail (exit code 1)
when the loaded rows stop matching the FSA's published counts."""
from pipeline import gate


def test_gate_passes_on_loaded_data(loaded):
    rows, failures = gate.failed_checks(loaded.connection)
    assert rows, "dq.reconciliation returned no checks"
    assert failures == []


def test_every_authority_reconciled_to_both_published_figures(loaded):
    loaded.execute("""SELECT check_name, count(*) FROM dq.reconciliation
                      WHERE check_name LIKE 'rows_match_%' GROUP BY 1""")
    counts = dict(loaded.fetchall())
    loaded.execute("SELECT count(*) FROM bronze.authority_scope")
    n_authorities = loaded.fetchone()[0]
    assert counts["rows_match_file_item_count"] == n_authorities
    assert counts["rows_match_api_establishment_count"] == n_authorities


def test_gate_fails_when_a_row_is_lost(loaded):
    loaded.execute("""DELETE FROM silver.establishment
                      WHERE fhrsid = (SELECT min(fhrsid) FROM silver.establishment)""")
    assert gate.run_gate(loaded.connection) == 1


def test_gate_fails_on_duplicated_row(loaded):
    loaded.execute("""INSERT INTO silver.establishment
                      SELECT * FROM silver.establishment LIMIT 1""")
    assert gate.run_gate(loaded.connection) == 1


def test_gate_fails_when_bronze_is_tampered_with(loaded):
    loaded.execute("""UPDATE bronze.raw_file SET content = content || '\\x00'::bytea
                      WHERE kind = 'fsa_authorities'""")
    assert gate.run_gate(loaded.connection) == 1
