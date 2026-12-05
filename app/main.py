"""Small demo web service: JSON logs, Prometheus metrics, graceful shutdown."""
import json
import logging
import os
import sys
import time
from datetime import UTC, datetime

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from starlette.responses import Response

VERSION = os.getenv("APP_VERSION", "0.0.0-dev")
ENVIRONMENT = os.getenv("ENVIRONMENT", "local")

REQUESTS = Counter(
    "http_requests_total", "Total HTTP requests", ["method", "path", "status"]
)
ERRORS = Counter(
    "http_request_errors_total", "HTTP requests that ended in a 5xx", ["method", "path"]
)
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)


class JsonFormatter(logging.Formatter):
    """One JSON object per line, so Alloy/Loki can parse fields without regex."""

    EXTRA_FIELDS = ("method", "path", "status", "duration_ms")

    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "timestamp": datetime.fromtimestamp(record.created, UTC).isoformat(),
            "level": record.levelname.lower(),
            "message": record.getMessage(),
            "env": ENVIRONMENT,
            "version": VERSION,
        }
        for field in self.EXTRA_FIELDS:
            if hasattr(record, field):
                entry[field] = getattr(record, field)
        if record.exc_info:
            entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(entry)


class DynamicStdoutHandler(logging.StreamHandler):
    """Use the current stdout so pytest can capture log output."""

    def emit(self, record: logging.LogRecord) -> None:
        self.stream = sys.stdout
        super().emit(record)


def configure_logging() -> logging.Logger:
    handler = DynamicStdoutHandler()
    handler.setFormatter(JsonFormatter())
    logger = logging.getLogger("app")
    logger.handlers = [handler]
    logger.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
    logger.propagate = False
    return logger


log = configure_logging()


def create_app() -> FastAPI:
    app = FastAPI(title="devops-task", version=VERSION, docs_url=None, redoc_url=None)

    @app.middleware("http")
    async def observe(request: Request, call_next):
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
        except Exception:  # noqa: BLE001 - last-resort handler, logged below
            log.exception("unhandled error", extra={"method": request.method})
            response = JSONResponse({"detail": "internal server error"}, status_code=500)
        elapsed = time.perf_counter() - start

        # Use the route template (not the raw URL) to keep label cardinality bounded.
        route = request.scope.get("route")
        path = route.path if route else "unmatched"
        REQUESTS.labels(request.method, path, str(status)).inc()
        LATENCY.labels(request.method, path).observe(elapsed)
        if status >= 500:
            ERRORS.labels(request.method, path).inc()

        level = logging.DEBUG if path in ("/health", "/metrics") else logging.INFO
        if status >= 500:
            level = logging.ERROR
        log.log(
            level,
            "request",
            extra={
                "method": request.method,
                "path": path,
                "status": status,
                "duration_ms": round(elapsed * 1000, 2),
            },
        )
        return response

    @app.get("/")
    async def root():
        return {"message": "Hello from DevOps Task!", "status": "running", "version": VERSION}

    @app.get("/health")
    async def health():
        return {"status": "ok"}

    @app.get("/metrics")
    async def metrics():
        return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)

    @app.get("/error")
    async def error():
        """Deliberate 500 for demoing alerts. Disabled unless ENABLE_FAULT_ENDPOINT=true."""
        if os.getenv("ENABLE_FAULT_ENDPOINT", "false").lower() != "true":
            return JSONResponse({"detail": "Not Found"}, status_code=404)
        raise RuntimeError("deliberate failure for observability demo")

    return app


app = create_app()


def main() -> None:
    import uvicorn

    log.info("starting")
    # uvicorn installs SIGTERM/SIGINT handlers: it stops accepting connections,
    # lets in-flight requests finish (up to the timeout), then exits 0.
    uvicorn.run(
        app,
        host=os.getenv("HOST", "0.0.0.0"),  # noqa: S104 - container binds all interfaces
        port=int(os.getenv("PORT", "8080")),
        log_config=None,
        access_log=False,
        timeout_graceful_shutdown=int(os.getenv("SHUTDOWN_TIMEOUT", "10")),
    )
    log.info("shutdown complete")


if __name__ == "__main__":
    main()