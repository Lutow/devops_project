# syntax=docker/dockerfile:1

# Base image pinned by version AND digest: rebuilds are reproducible and a
# re-pushed tag upstream cannot silently change what we ship.
ARG PYTHON_IMAGE=python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

# ---------------------------------------------------------------- builder
FROM ${PYTHON_IMAGE} AS builder

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

# Venv without pip: the image's pip installs into it, so no pip is shipped.
RUN python -m venv --without-pip /opt/venv

COPY requirements.txt .
# Fully locked tree: every package pinned and hash-verified, no resolution.
RUN pip --python /opt/venv/bin/python install --require-hashes --no-deps -r requirements.txt

# ---------------------------------------------------------------- runtime
FROM ${PYTHON_IMAGE} AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PATH="/opt/venv/bin:${PATH}"

# Unprivileged user, no login shell, no home. Remove pip from the runtime
# image: nothing should be installed at runtime, and it drops pip's CVEs.
RUN useradd --system --user-group --uid 10001 --no-create-home \
        --shell /usr/sbin/nologin appuser \
    && python -m pip uninstall --yes --quiet pip

WORKDIR /app

# Dependencies and code stay owned by root: the app user can read and run
# them but cannot modify them.
COPY --from=builder /opt/venv /opt/venv
COPY app/ ./app/
RUN python -m compileall -q /app/app

# Build metadata injected by CI (commit SHA): shown in /health and app_info.
# Not a secret; never pass credentials as build args (they stay in history).
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}
# image.source links the GHCR package to this repository, which grants the
# repo's workflow token write access to it.
LABEL org.opencontainers.image.title="tasks-api" \
      org.opencontainers.image.source="https://github.com/Lutow/devops_project" \
      org.opencontainers.image.revision="${APP_VERSION}"

USER 10001:10001

EXPOSE 8000

HEALTHCHECK --interval=10s --timeout=3s --start-period=20s --retries=3 \
    CMD ["python", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2).status == 200 else 1)"]

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
