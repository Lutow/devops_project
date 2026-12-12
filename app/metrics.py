"""Prometheus metrics exposed on /metrics."""

from prometheus_client import Counter, Gauge, Histogram

HTTP_REQUESTS = Counter(
    "http_requests_total",
    "Total HTTP requests",
    ["method", "path", "status"],
)
HTTP_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)
HTTP_IN_PROGRESS = Gauge(
    "http_requests_in_progress",
    "HTTP requests currently being served",
)
DB_UP = Gauge(
    "app_database_up",
    "1 if the last health check reached the database, else 0",
)
TASKS_CREATED = Counter(
    "app_tasks_created_total",
    "Number of tasks created",
)
APP_INFO = Gauge(
    "app_info",
    "Application build information",
    ["version"],
)
