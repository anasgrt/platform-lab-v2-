#!/usr/bin/env bash
# =============================================================================
# create-service.sh — Generate a Python Flask microservice scaffold
# with TeamCity pipeline, Helm chart, GitOps config, and monitoring
# =============================================================================
set -euo pipefail

OUTPUT_BASE="${OUTPUT_BASE:-$(pwd)/generated-services}"
SERVICE_NAME=""
TEAM_NAME=""

usage() {
  echo "Usage: $0 --name <service-name> --team <team-name>"
  echo "  --name    Service name (lowercase, hyphens)"
  echo "  --team    Team that owns this service"
  exit 1
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --name) SERVICE_NAME="$2"; shift 2 ;;
    --team) TEAM_NAME="$2"; shift 2 ;;
    *) echo "Unknown: $1"; usage ;;
  esac
done

[[ -z "$SERVICE_NAME" || -z "$TEAM_NAME" ]] && { echo "ERROR: --name and --team required"; usage; }
[[ ! "$SERVICE_NAME" =~ ^[a-z][a-z0-9-]*$ ]] && { echo "ERROR: Name: lowercase+hyphens"; exit 1; }

OUTPUT_DIR="$OUTPUT_BASE/$SERVICE_NAME"

echo "============================================"
echo " Creating Python service: $SERVICE_NAME"
echo " Team: $TEAM_NAME"
echo "============================================"

# ── Directory structure ────────────────────────────────────────────────────
mkdir -p "$OUTPUT_DIR"/{tests,helm-chart/templates,gitops/{dev,staging,production},.teamcity}

# ── requirements.txt ───────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/requirements.txt" << REQEOF
flask==3.1.1
gunicorn==23.0.0
prometheus-client==0.22.1
REQEOF

# ── Application ────────────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/app.py" << 'APPEOF'
import os
import logging
from flask import Flask, jsonify

app = Flask(__name__)

APP_ENV = os.getenv("APP_ENV", "dev")
POD_NAME = os.getenv("POD_NAME", "unknown")
POD_NAMESPACE = os.getenv("POD_NAMESPACE", "unknown")

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(name)s - %(message)s")
logger = logging.getLogger(__name__)

@app.route("/healthz")
def healthz():
    return jsonify({"status": "UP"})

@app.route("/readyz")
def readyz():
    return jsonify({"status": "UP"})

@app.route("/")
def root():
    return jsonify({"service": os.getenv("SERVICE_NAME", "unknown"), "version": "0.1.0", "environment": APP_ENV})

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
APPEOF

# ── Test stub ──────────────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/tests/test_app.py" << 'TESTEOF'
from app import app

def test_healthz():
    client = app.test_client()
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.get_json()["status"] == "UP"

def test_root():
    client = app.test_client()
    resp = client.get("/")
    assert resp.status_code == 200
TESTEOF

# ── Dockerfile ─────────────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/Dockerfile" << 'DEOF'
FROM python:3.12-slim
RUN groupadd -r app -g 1000 && useradd -r -u 1000 -g app -d /app app
WORKDIR /app
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py ./
USER 1000:1000
EXPOSE 8080
ENTRYPOINT ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "2", "--access-logfile", "-", "app:app"]
DEOF

# ── Helm chart ─────────────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/helm-chart/Chart.yaml" << EOF
apiVersion: v2
name: ${SERVICE_NAME}
description: ${SERVICE_NAME} — managed by Platform Enablement Team
type: application
version: 0.1.0
appVersion: "0.1.0"
EOF

cat > "$OUTPUT_DIR/helm-chart/values.yaml" << EOF
replicaCount: 2
image:
  repository: ${SERVICE_NAME}
  tag: "0.1.0"
app:
  environment: "dev"
  logLevel: "INFO"
service:
  type: ClusterIP
  port: 80
  targetPort: 8080
resources:
  requests: { cpu: 100m, memory: 64Mi }
  limits: { cpu: 500m, memory: 128Mi }
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1000
livenessProbe:
  httpGet: { path: /healthz, port: http }
  initialDelaySeconds: 5
readinessProbe:
  httpGet: { path: /readyz, port: http }
  initialDelaySeconds: 3
serviceMonitor:
  enabled: true
  path: /metrics
networkPolicy:
  enabled: true
EOF

# ── GitOps overlays ────────────────────────────────────────────────────────
for ENV in dev staging production; do
  cat > "$OUTPUT_DIR/gitops/$ENV/kustomization.yaml" << EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $ENV
images:
  - name: ${SERVICE_NAME}
    newName: ${SERVICE_NAME}
    newTag: "0.1.0"
labels:
  - pairs:
      environment: $ENV
      team: ${TEAM_NAME}
      app.kubernetes.io/name: ${SERVICE_NAME}
      app.kubernetes.io/part-of: ${TEAM_NAME}
    includeSelectors: false
EOF
done

# ── TeamCity settings.kts stub ─────────────────────────────────────────────
cat > "$OUTPUT_DIR/.teamcity/settings.kts" << KTSEOF
import jetbrains.buildServer.configs.kotlin.*
// import platform.pythonMicroservicePipeline  // From shared library

version = "2024.12"

project {
    description = "${SERVICE_NAME} — Team: ${TEAM_NAME}"
    // In production setup with shared library:
    // pythonMicroservicePipeline(serviceName = "${SERVICE_NAME}")
}
KTSEOF

# ── README ─────────────────────────────────────────────────────────────────
cat > "$OUTPUT_DIR/README.md" << EOF
# ${SERVICE_NAME}

**Team:** ${TEAM_NAME} | **Type:** Python Flask | **Generated:** $(date -u +%Y-%m-%dT%H:%M:%SZ)

## Quick Start
\`\`\`bash
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
python app.py
curl http://localhost:8080/healthz
\`\`\`

## Endpoints
| Path | Description |
|------|-------------|
| / | Service info |
| /healthz | Liveness probe |
| /readyz | Readiness probe |
| /metrics | Prometheus metrics |

## Deployment
Pipeline: TeamCity build chain → ArgoCD GitOps
Environments: dev (auto) → staging (auto) → production (manual)
EOF

echo ""
echo "============================================"
echo " Service '${SERVICE_NAME}' created!"
find "$OUTPUT_DIR" -type f | wc -l
echo " files generated at $OUTPUT_DIR"
echo "============================================"
