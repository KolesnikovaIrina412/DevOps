import json
import logging
import sys
from datetime import datetime, timezone
from time import perf_counter
from uuid import uuid4

from flask import Flask, g, request


class LibraryFlask(Flask):
    def log_exception(self, exc_info):
        # Тип ошибки попадёт в журнал без текста исключения и параметров SQL.
        g.error_type = exc_info[0].__name__


def configure_request_logging(app):
    logger = logging.getLogger("library.requests")
    if not logger.handlers:
        logger.addHandler(logging.StreamHandler(sys.stdout))
    logger.setLevel(logging.INFO)
    logger.propagate = False

    # Стандартная строка доступа Werkzeug содержит URL с параметрами запроса.
    logging.getLogger("werkzeug").setLevel(logging.WARNING)

    @app.before_request
    def start_request():
        g.request_id = str(uuid4())
        g.request_started = perf_counter()

    @app.after_request
    def log_response(response):
        status = response.status_code
        if status >= 500:
            level, result = logging.ERROR, "server_error"
        elif status >= 400:
            level, result = logging.WARNING, "client_error"
        elif status >= 300:
            level, result = logging.INFO, "redirect"
        else:
            level, result = logging.INFO, "success"

        methods = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}
        record = {
            "timestamp": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "level": logging.getLevelName(level),
            "event": "http_request",
            "method": request.method if request.method in methods else "OTHER",
            "route": request.url_rule.rule if request.url_rule else "unmatched",
            "status_code": status,
            "result": result,
            "request_id": g.request_id,
            "duration_ms": round((perf_counter() - g.request_started) * 1000, 3),
        }
        if hasattr(g, "error_type"):
            record["error_type"] = g.error_type

        logger.log(level, json.dumps(record, ensure_ascii=False))
        response.headers["X-Request-ID"] = g.request_id
        return response
