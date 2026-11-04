import psycopg
import pytest

from pipeline import config


@pytest.fixture(scope="session")
def db():
    try:
        conn = psycopg.connect(config.DATABASE_URL)
    except psycopg.OperationalError as e:
        pytest.skip(f"PostgreSQL not reachable: {e}")
    yield conn
    conn.close()


@pytest.fixture
def cur(db):
    """A cursor inside a transaction that is always rolled back."""
    with db.cursor() as c:
        yield c
    db.rollback()


@pytest.fixture
def loaded(cur):
    cur.execute("SELECT to_regclass('silver.establishment') IS NOT NULL")
    if not cur.fetchone()[0]:
        pytest.skip("pipeline has not been run (python -m pipeline.run)")
    return cur


def one(cur, sql, *params):
    cur.execute(sql, params)
    return cur.fetchone()[0]
