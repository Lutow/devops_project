import os

# Must be set before the app is imported: unit tests use in-memory SQLite.
os.environ["DATABASE_URL"] = "sqlite+pysqlite:///:memory:"
os.environ["DB_CONNECT_RETRIES"] = "1"

import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app.db import Base, engine  # noqa: E402
from app.main import app  # noqa: E402


@pytest.fixture
def client():
    with TestClient(app) as c:  # runs the lifespan (wait_for_db + create_all)
        yield c
    Base.metadata.drop_all(bind=engine)
