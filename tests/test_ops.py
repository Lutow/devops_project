import json
import logging

from app.db import get_db
from app.logging_config import JsonFormatter
from app.main import app


def test_liveness(client):
    resp = client.get("/health/live")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok"}


def test_health_ok(client):
    resp = client.get("/health")
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert body["database"] == "ok"


def test_health_db_down(client):
    class BrokenSession:
        def execute(self, *_):
            raise RuntimeError("connection refused")

    app.dependency_overrides[get_db] = lambda: BrokenSession()
    try:
        resp = client.get("/health")
    finally:
        app.dependency_overrides.clear()
    assert resp.status_code == 503
    assert resp.json()["database"] == "unreachable"
    assert "app_database_up 0.0" in client.get("/metrics").text


def test_metrics_exposed(client):
    client.post("/tasks", json={"title": "x"})
    client.get("/tasks/12345")
    resp = client.get("/metrics")
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("text/plain")
    text = resp.text
    assert 'http_requests_total{method="POST",path="/tasks",status="201"}' in text
    # Route template is used as label, not the raw URL.
    assert 'path="/tasks/{task_id}",status="404"' in text
    assert "http_request_duration_seconds_bucket" in text
    assert "app_tasks_created_total" in text


def test_request_id_propagated(client):
    resp = client.get("/health/live", headers={"x-request-id": "abc123"})
    assert resp.headers["x-request-id"] == "abc123"
    assert client.get("/health/live").headers["x-request-id"]


def test_json_formatter_includes_extra_fields():
    record = logging.makeLogRecord(
        {
            "name": "app",
            "levelname": "INFO",
            "msg": "request completed",
            "status_code": 200,
            "duration_ms": 1.5,
        }
    )
    line = json.loads(JsonFormatter().format(record))
    assert line["message"] == "request completed"
    assert line["level"] == "INFO"
    assert line["status_code"] == 200
    assert line["duration_ms"] == 1.5
    assert "timestamp" in line


def test_json_formatter_includes_exception():
    try:
        raise ValueError("boom")
    except ValueError:
        import sys

        record = logging.makeLogRecord(
            {"msg": "failed", "levelname": "ERROR", "exc_info": sys.exc_info()}
        )
    line = json.loads(JsonFormatter().format(record))
    assert "ValueError: boom" in line["exception"]


def test_json_formatter_adds_request_id_from_context():
    from app.logging_config import request_id_var

    token = request_id_var.set("req-42")
    try:
        record = logging.makeLogRecord({"msg": "task created", "color_message": "x"})
        line = json.loads(JsonFormatter().format(record))
    finally:
        request_id_var.reset(token)
    assert line["request_id"] == "req-42"
    assert "color_message" not in line
