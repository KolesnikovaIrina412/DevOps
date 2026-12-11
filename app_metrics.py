import os
from time import perf_counter

from flask import Response, g, request
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    REGISTRY,
    CollectorRegistry,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
    multiprocess,
)


HTTP_REQUESTS = Counter(
    "library_http_requests_total",
    "Number of completed HTTP requests",
    ["route", "status_class"],
)

HTTP_DURATION = Histogram(
    "library_http_request_duration_seconds",
    "HTTP response time in seconds",
    ["route"],
)

APP_HEALTH = Gauge(
    "library_app_healthy",
    "Result of the latest health check: 1 for healthy, 0 for unhealthy",
    multiprocess_mode="mostrecent",
)

BOOK_VIEWS = Counter(
    "library_book_views_total",
    "Number of successful GET requests for book detail pages",
)


def configure_metrics(app):
    @app.after_request
    def record_metrics(response):
        if request.endpoint == "metrics":
            return response

        route = request.url_rule.rule if request.url_rule else "unmatched"
        status = response.status_code
        status_class = f"{status // 100}xx"

        HTTP_REQUESTS.labels(route, status_class).inc()
        HTTP_DURATION.labels(route).observe(perf_counter() - g.request_started)

        if request.endpoint == "health":
            APP_HEALTH.set(1 if status == 200 else 0)

        if request.endpoint == "books.view" and request.method == "GET" and status == 200:
            BOOK_VIEWS.inc()

        return response

    @app.get("/metrics")
    def metrics():
        registry = REGISTRY
        if os.environ.get("PROMETHEUS_MULTIPROC_DIR"):
            registry = CollectorRegistry()
            multiprocess.MultiProcessCollector(registry)

        return Response(generate_latest(registry), content_type=CONTENT_TYPE_LATEST)
