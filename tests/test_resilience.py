"""Behaviour that keeps the API healthy when the database is slow or gone."""

import inspect

import pytest
from sqlalchemy import event

from app.db import DB_CONNECT_TIMEOUT_S, build_engine
from app.main import liveness


def test_liveness_runs_on_event_loop():
    # A sync endpoint runs in the shared thread pool: if DB calls exhaust it
    # (unreachable DB), liveness would time out and Kubernetes would restart
    # healthy API pods. An async endpoint never waits for a pool thread.
    assert inspect.iscoroutinefunction(liveness)


def test_postgres_connections_time_out_quickly():
    engine = build_engine("postgresql+psycopg://u:p@db.invalid:5432/x")
    seen: dict = {}

    @event.listens_for(engine, "do_connect")
    def capture(dialect, conn_rec, cargs, cparams):
        seen.update(cparams)
        raise RuntimeError("stop before any network call")

    with pytest.raises(Exception, match="stop before any network call"):
        engine.connect()
    assert seen["connect_timeout"] == DB_CONNECT_TIMEOUT_S
    assert DB_CONNECT_TIMEOUT_S <= 5
