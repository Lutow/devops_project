"""FastAPI application: wiring, observability middleware, health and metrics."""

import logging
import time
import uuid
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import Depends, FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from sqlalchemy import text
from sqlalchemy.orm import Session

from app import tasks
from app.config import settings
from app.db import get_db, init_db, wait_for_db
from app.logging_config import request_id_var, setup_logging
from app.metrics import (
    APP_INFO,
    DB_UP,
    HTTP_IN_PROGRESS,
    HTTP_LATENCY,
    HTTP_REQUESTS,
)

setup_logging(settings.log_level)
logger = logging.getLogger("app")

# Probe / scrape endpoints are hit every few seconds: log them at DEBUG only.
QUIET_PATHS = {"/health", "/health/live", "/metrics"}


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    logger.info("starting", extra={"version": settings.app_version})
    wait_for_db(settings.db_connect_retries, settings.db_connect_delay_s)
    init_db()
    APP_INFO.labels(version=settings.app_version).set(1)
    yield
    logger.info("shutting down")


app = FastAPI(title="Tasks API", version=settings.app_version, lifespan=lifespan)
app.include_router(tasks.router)


@app.middleware("http")
async def observe_requests(request: Request, call_next) -> Response:
    request_id = request.headers.get("x-request-id") or uuid.uuid4().hex
    token = request_id_var.set(request_id)
    start = time.perf_counter()
    status_code = 500
    HTTP_IN_PROGRESS.inc()
    try:
        response = await call_next(request)
        status_code = response.status_code
        response.headers["x-request-id"] = request_id
        return response
    except Exception:
        logger.exception("unhandled error")
        raise
    finally:
        HTTP_IN_PROGRESS.dec()
        duration = time.perf_counter() - start
        # Use the route template (/tasks/{task_id}) to keep label cardinality low.
        route = request.scope.get("route")
        path = getattr(route, "path", "unmatched")
        HTTP_REQUESTS.labels(request.method, path, str(status_code)).inc()
        HTTP_LATENCY.labels(request.method, path).observe(duration)
        level = logging.DEBUG if path in QUIET_PATHS else logging.INFO
        logger.log(
            level,
            "request completed",
            extra={
                "method": request.method,
                "path": request.url.path,
                "route": path,
                "status_code": status_code,
                "duration_ms": round(duration * 1000, 2),
                "client_ip": request.client.host if request.client else None,
            },
        )
        request_id_var.reset(token)


@app.get("/health/live", tags=["ops"])
async def liveness() -> dict:
    """Process is up. Does not touch dependencies (for liveness probes).

    async: served on the event loop, never queued behind DB calls that may
    have exhausted the thread pool.
    """
    return {"status": "ok"}


@app.get("/health", tags=["ops"])
def health(db: Session = Depends(get_db)) -> JSONResponse:
    """Full health check, including database connectivity."""
    try:
        db.execute(text("SELECT 1"))
        DB_UP.set(1)
        return JSONResponse(
            {"status": "ok", "database": "ok", "version": settings.app_version}
        )
    except Exception as exc:
        DB_UP.set(0)
        logger.error("health check failed", extra={"error": str(exc)})
        return JSONResponse(
            {
                "status": "error",
                "database": "unreachable",
                "version": settings.app_version,
            },
            status_code=503,
        )


@app.get("/metrics", tags=["ops"], include_in_schema=False)
def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
