"""Reconciliation gate. Reads dq.reconciliation and fails (exit 1) if any check fails.

Run on its own:  python -m pipeline.gate
"""
import sys

import psycopg

from pipeline import config


def failed_checks(conn):
    """Return (all_rows, failing_rows) from dq.reconciliation."""
    with conn.cursor() as cur:
        cur.execute("""SELECT check_name, la_code, expected, actual, target_source
                       FROM dq.reconciliation ORDER BY check_name, la_code""")
        rows = cur.fetchall()
    if not rows:
        # An empty reconciliation is itself a failure: nothing was checked.
        return rows, [("no_checks_ran", None, 1, 0, "internal")]
    return rows, [r for r in rows if r[2] != r[3]]


def run_gate(conn):
    rows, failures = failed_checks(conn)
    print(f"{'check':<40} {'LA':>5} {'expected':>9} {'actual':>9}  result")
    for name, la, exp, act, _src in rows:
        print(f"{name:<40} {la or '-':>5} {exp:>9} {act:>9}  {'PASS' if exp == act else 'FAIL'}")
    if failures:
        print(f"\nRECONCILIATION GATE FAILED: {len(failures)} check(s) did not match. Run stopped.")
        return 1
    print(f"\nReconciliation gate passed: {len(rows)} checks.")
    return 0


def main():
    with psycopg.connect(config.DATABASE_URL) as conn:
        return run_gate(conn)


if __name__ == "__main__":
    sys.exit(main())
