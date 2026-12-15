"""Integration tests against a real PostgreSQL.

Skipped unless TEST_POSTGRES_URL is set, e.g.
    TEST_POSTGRES_URL=postgresql+psycopg://app:<pw>@localhost:5433/tasks pytest
The tables of that database are dropped: never point it at real data.
"""

import os
import threading

import pytest
from sqlalchemy import create_engine, inspect

from app.db import Base, init_db

PG_URL = os.getenv("TEST_POSTGRES_URL")

pytestmark = pytest.mark.skipif(not PG_URL, reason="TEST_POSTGRES_URL not set")


@pytest.fixture
def pg_engine():
    engine = create_engine(PG_URL, pool_size=10)
    Base.metadata.drop_all(bind=engine)
    yield engine
    engine.dispose()


def test_init_db_concurrent_replicas(pg_engine):
    """Several replicas starting at once on an empty DB must all succeed.

    Without serialization, concurrent CREATE TABLE statements race and the
    loser fails with UniqueViolation, crashing that pod at startup.
    """
    workers, rounds = 8, 20
    errors: list[Exception] = []

    # Pre-open the pooled connections so all threads reach CREATE TABLE at
    # nearly the same time (connection setup would otherwise stagger them).
    conns = [pg_engine.connect() for _ in range(workers)]
    for c in conns:
        c.close()

    for _ in range(rounds):
        Base.metadata.drop_all(bind=pg_engine)
        barrier = threading.Barrier(workers)

        def start_replica(barrier: threading.Barrier = barrier) -> None:
            barrier.wait()
            try:
                init_db(pg_engine)
            except Exception as exc:  # collected and asserted below
                errors.append(exc)

        threads = [threading.Thread(target=start_replica) for _ in range(workers)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

    assert errors == []
    assert "tasks" in inspect(pg_engine).get_table_names()
