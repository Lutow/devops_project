"""Database engine, session factory and startup helpers."""

import logging
import time
from collections.abc import Iterator

from sqlalchemy import create_engine, text
from sqlalchemy.engine import Engine
from sqlalchemy.orm import DeclarativeBase, Session, sessionmaker
from sqlalchemy.pool import StaticPool

from app.config import settings

logger = logging.getLogger(__name__)

# Fail fast when the DB host does not answer (network partition), instead of
# holding a worker thread for the OS TCP timeout (~2 min).
DB_CONNECT_TIMEOUT_S = 3


class Base(DeclarativeBase):
    pass


def build_engine(url: str) -> Engine:
    if url.startswith("sqlite"):
        # In-memory SQLite shared across threads: used by the unit tests only.
        return create_engine(
            url, connect_args={"check_same_thread": False}, poolclass=StaticPool
        )
    # pool_pre_ping transparently replaces connections dropped by a DB restart.
    return create_engine(
        url,
        pool_pre_ping=True,
        pool_size=5,
        max_overflow=5,
        connect_args={"connect_timeout": DB_CONNECT_TIMEOUT_S},
    )


engine = build_engine(settings.database_url)
SessionLocal = sessionmaker(bind=engine, autoflush=False, expire_on_commit=False)


def get_db() -> Iterator[Session]:
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()


def wait_for_db(retries: int, delay_s: float) -> None:
    """Block until the database answers, so the app survives a slow DB start."""
    for attempt in range(1, retries + 1):
        try:
            with engine.connect() as conn:
                conn.execute(text("SELECT 1"))
            logger.info("database reachable", extra={"attempt": attempt})
            return
        except Exception as exc:
            logger.warning(
                "database not reachable yet",
                extra={"attempt": attempt, "max_attempts": retries, "error": str(exc)},
            )
            if attempt == retries:
                raise
            time.sleep(delay_s)


SCHEMA_LOCK_ID = 7_310_001  # arbitrary, app-wide advisory lock key


def init_db(bind: Engine | None = None) -> None:
    """Create missing tables. Safe when several replicas start at once."""
    # Import models so they are registered on Base.metadata.
    from app import models  # noqa: F401

    with (bind or engine).begin() as conn:
        if conn.dialect.name == "postgresql":
            # Replicas starting together would race on CREATE TABLE and the
            # loser would crash (UniqueViolation). Serialize schema creation;
            # the lock is released when this transaction commits.
            conn.execute(
                text("SELECT pg_advisory_xact_lock(:key)"), {"key": SCHEMA_LOCK_ID}
            )
        Base.metadata.create_all(bind=conn)
