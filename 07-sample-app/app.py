import os
import logging
from datetime import datetime, timezone
from flask import Flask, jsonify, request, abort
from prometheus_client import Counter, Histogram, generate_latest, CONTENT_TYPE_LATEST

app = Flask(__name__)

# ── Configuration ──────────────────────────────────────────────────────────
APP_ENV = os.getenv("APP_ENV", "dev")
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO")
POD_NAME = os.getenv("POD_NAME", "unknown")
POD_NAMESPACE = os.getenv("POD_NAMESPACE", "unknown")

logging.basicConfig(
    level=getattr(logging, LOG_LEVEL.upper(), logging.INFO),
    format="%(asctime)s [%(levelname)s] %(name)s - %(message)s",
)
logger = logging.getLogger("claims-processor")

# ── Prometheus Metrics ─────────────────────────────────────────────────────
CLAIMS_CREATED = Counter("claims_created_total", "Total claims created")
CLAIMS_PROCESSED = Counter("claims_processed_total", "Total claims processed", ["status"])
REQUEST_DURATION = Histogram(
    "http_request_duration_seconds",
    "HTTP request duration",
    ["method", "endpoint"],
)

# ── In-memory storage ─────────────────────────────────────────────────────
claims: dict[str, dict] = {}
id_counter = 0


# ── Health endpoints (K8s probes) ──────────────────────────────────────────
@app.route("/healthz")
def healthz():
    return jsonify({"status": "UP"})


@app.route("/readyz")
def readyz():
    return jsonify({"status": "UP"})


# ── Prometheus metrics endpoint ────────────────────────────────────────────
@app.route("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}


# ── Root / info endpoint ──────────────────────────────────────────────────
@app.route("/")
def root():
    return jsonify({
        "service": "claims-processor",
        "version": "1.0.0",
        "environment": APP_ENV,
        "pod": POD_NAME,
        "namespace": POD_NAMESPACE,
    })


# ── Claims API ────────────────────────────────────────────────────────────
@app.route("/api/v1/claims", methods=["GET"])
def list_claims():
    with REQUEST_DURATION.labels(method="GET", endpoint="/api/v1/claims").time():
        logger.info("Listing all claims, count=%d", len(claims))
        return jsonify({
            "claims": list(claims.values()),
            "total": len(claims),
            "environment": APP_ENV,
        })


@app.route("/api/v1/claims", methods=["POST"])
def create_claim():
    with REQUEST_DURATION.labels(method="POST", endpoint="/api/v1/claims").time():
        data = request.get_json(silent=True)
        if not data or not data.get("title"):
            abort(400, description="title is required")

        global id_counter
        id_counter += 1
        claim_id = f"CLM-{id_counter:04d}"

        doc = {
            "id": claim_id,
            "title": data["title"],
            "content": data.get("content", ""),
            "status": "RECEIVED",
            "createdAt": datetime.now(timezone.utc).isoformat(),
        }
        claims[claim_id] = doc
        CLAIMS_CREATED.inc()
        logger.info("Claim created: id=%s, title=%s", claim_id, data["title"])

        return jsonify(doc), 201


@app.route("/api/v1/claims/<claim_id>", methods=["GET"])
def get_claim(claim_id):
    with REQUEST_DURATION.labels(method="GET", endpoint="/api/v1/claims/:id").time():
        doc = claims.get(claim_id)
        if doc is None:
            logger.warning("Claim not found: id=%s", claim_id)
            abort(404, description=f"Claim {claim_id} not found")
        return jsonify(doc)


@app.route("/api/v1/claims/<claim_id>/process", methods=["PUT"])
def process_claim(claim_id):
    with REQUEST_DURATION.labels(method="PUT", endpoint="/api/v1/claims/:id/process").time():
        doc = claims.get(claim_id)
        if doc is None:
            abort(404, description=f"Claim {claim_id} not found")
        doc["status"] = "PROCESSED"
        CLAIMS_PROCESSED.labels(status="success").inc()
        logger.info("Claim processed: id=%s, status=PROCESSED", claim_id)
        return jsonify(doc)


@app.route("/api/v1/claims/<claim_id>", methods=["DELETE"])
def delete_claim(claim_id):
    if claim_id not in claims:
        abort(404, description=f"Claim {claim_id} not found")
    del claims[claim_id]
    logger.info("Claim deleted: id=%s", claim_id)
    return jsonify({"status": "deleted", "id": claim_id})


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
