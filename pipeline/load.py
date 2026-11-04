"""Load bronze files into PostgreSQL unchanged (bytea), after checking each file's
SHA-256 against the manifest. All parsing happens in SQL."""
import hashlib
import json

import psycopg

from pipeline import config


def load_bronze(conn):
    manifest = json.loads(config.MANIFEST.read_text())
    with conn.cursor() as cur:
        cur.execute("TRUNCATE bronze.raw_file, bronze.authority_scope")
        for code, a in config.AUTHORITIES.items():
            cur.execute("INSERT INTO bronze.authority_scope VALUES (%s, %s, %s)",
                        (code, a["name"], a["lad_code"]))
        for f in manifest["files"]:
            body = (config.BRONZE_DIR / f["path"]).read_bytes()
            if hashlib.sha256(body).hexdigest() != f["sha256"]:
                raise RuntimeError(f"{f['path']} does not match its manifest SHA-256")
            cur.execute(
                """INSERT INTO bronze.raw_file
                   (path, kind, source_url, sha256, bytes, retrieved_at, la_code, content)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s)""",
                (f["path"], f["kind"], f["source_url"], f["sha256"], f["bytes"],
                 f["retrieved_at"], f.get("la_code"), body))
    print(f"Loaded {len(manifest['files'])} bronze files")


def run_sql_file(conn, path):
    with conn.cursor() as cur:
        cur.execute(path.read_text())
    print(f"  ran {path.relative_to(config.ROOT)}")


if __name__ == "__main__":
    with psycopg.connect(config.DATABASE_URL, autocommit=False) as conn:
        run_sql_file(conn, config.SQL_DIR / "00_setup.sql")
        load_bronze(conn)
