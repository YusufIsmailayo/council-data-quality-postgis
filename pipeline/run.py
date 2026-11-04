"""Run the whole pipeline: download -> bronze -> silver -> reconciliation gate -> DQ,
spatial, fuzzy -> gold -> report.

    python -m pipeline.run                  # full run, fresh download
    python -m pipeline.run --skip-download  # reuse the files listed in manifest.json

Exits non-zero, before any gold table is built, if the reconciliation gate fails.
"""
import argparse
import sys

import psycopg

from pipeline import config, download, gate, load, report

SILVER = ["00_setup.sql", "10_functions.sql", "20_silver_fsa.sql", "21_silver_geo.sql",
          "30_reconciliation.sql"]
AFTER_GATE = ["40_dq_checks.sql", "50_spatial_checks.sql", "60_fuzzy_match.sql",
              "70_gold.sql"]


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--skip-download", action="store_true")
    args = p.parse_args(argv)

    if not args.skip_download:
        download.main()

    with psycopg.connect(config.DATABASE_URL) as conn:
        load.run_sql_file(conn, config.SQL_DIR / "00_setup.sql")
        load.load_bronze(conn)
        for name in SILVER[1:]:
            load.run_sql_file(conn, config.SQL_DIR / name)
        conn.commit()

        if gate.run_gate(conn) != 0:
            return 1

        for name in AFTER_GATE:
            load.run_sql_file(conn, config.SQL_DIR / name)
        conn.commit()

        report.main(conn)
    return 0


if __name__ == "__main__":
    sys.exit(main())
