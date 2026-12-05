# syntax=docker/dockerfile:1.7

# ---- build stage: install dependencies into an isolated directory ----------
# Python minor version MUST match the distroless runtime (python3-debian12 = 3.11).
FROM python:3.11.11-slim-bookworm AS build
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /build
COPY requirements.txt .
RUN pip install --target=/deps -r requirements.txt

# ---- runtime stage: distroless, non-root, no shell -------------------------
# Pin by digest in CI/release (`docker buildx imagetools inspect <tag>`); the tag
# below is the human-readable version of that pin.
FROM gcr.io/distroless/python3-debian12:nonroot

ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small FastAPI service for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/AlaminSheikhNaim/DevOps-Web-Deployment-for-Care-Guide" \
      org.opencontainers.image.licenses="MIT"

ENV PYTHONPATH=/deps \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080 \
    LOG_LEVEL=INFO \
    ENVIRONMENT=production

COPY --from=build /deps /deps
COPY app /app/app
WORKDIR /app

# distroless:nonroot runs as uid/gid 65532 already; stated explicitly for clarity.
USER 65532:65532
EXPOSE 8080

# No curl/shell in distroless, so the probe uses the interpreter itself.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python3", "-c", "import os,urllib.request as u; u.urlopen('http://127.0.0.1:%s/health' % os.environ.get('PORT','8080'), timeout=2)"]

# Exec form: python is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["python3", "-m", "app.main"]
