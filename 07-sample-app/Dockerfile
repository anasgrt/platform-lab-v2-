# =============================================================================
# Dockerfile — Python Flask (3.12)
# =============================================================================

FROM python:3.12-slim

# Security: non-root user (Kyverno requires runAsNonRoot)
RUN groupadd -r appgroup -g 1000 && \
    useradd -r -u 1000 -g appgroup -d /app -s /sbin/nologin appuser

WORKDIR /app

# Install dependencies first (layer caching)
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Copy application
COPY app.py ./

# Security: non-root
USER 1000:1000

EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8080/healthz')" || exit 1

ENTRYPOINT ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "2", "--access-logfile", "-", "app:app"]
