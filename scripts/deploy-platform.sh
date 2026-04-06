#!/usr/bin/env bash
# =============================================================================
# deploy-platform.sh — Deploys all platform components on RKE2
# Run from rke2-server: sudo /vagrant/scripts/deploy-platform.sh
# =============================================================================
set -euo pipefail

export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH=$PATH:/var/lib/rancher/rke2/bin

VAGRANT_DIR="/vagrant"

log() { echo -e "\n╔══════════════════════════════════════╗\n║  $1\n╚══════════════════════════════════════╝\n"; }

# Wait for cluster CPU to settle before deploying next component
wait_for_stable() {
  local phase="$1"
  echo "  ⏳ Waiting for cluster to stabilise after ${phase}..."
  local attempt=0
  while [[ $attempt -lt 12 ]]; do
    # Get server CPU % — proceed once it drops below 60%
    local cpu_pct
    cpu_pct=$(kubectl top nodes --no-headers 2>/dev/null \
      | awk '/rke2-server/ {gsub(/%/,"",$3); print $3}') || true
    if [[ -n "$cpu_pct" && "$cpu_pct" -lt 60 ]]; then
      echo "  ✓ Cluster stable (CPU ${cpu_pct}%)"
      return 0
    fi
    echo "    … CPU at ${cpu_pct:-??}%, waiting 15s ($(( attempt+1 ))/12)"
    sleep 15
    attempt=$(( attempt + 1 ))
  done
  echo "  ⚠ Proceeding after timeout (cluster may still be busy)"
}

# ── Phase 1: Cluster Config (lightweight, no images to pull) ──────────────
log "Phase 1: Cluster Configuration"
kubectl apply -f "$VAGRANT_DIR/03-gitops-repo/cluster-config/namespaces/"
kubectl apply -f "$VAGRANT_DIR/03-gitops-repo/cluster-config/rbac/"
kubectl apply -f "$VAGRANT_DIR/03-gitops-repo/cluster-config/network-policies/"

# ── Phase 2: ArgoCD ───────────────────────────────────────────────────────
log "Phase 2: ArgoCD"
helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true
helm repo update argo

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --set server.service.type=NodePort \
  --set server.service.nodePortHttp=30880 \
  --set server.service.nodePortHttps=30443 \
  --set controller.args.appResyncPeriod=30 \
  --set dex.enabled=false \
  --set notifications.enabled=false \
  --set 'configs.secret.argocdServerAdminPassword=$2a$10$UFLanxQa8GG3KgjJ6XqOiu.AgvAioeacLfD8f/wrTIQ7LmqgdgnT.' \
  --set repoServer.readinessProbe.timeoutSeconds=10 \
  --set repoServer.readinessProbe.periodSeconds=15 \
  --set repoServer.livenessProbe.timeoutSeconds=10 \
  --set repoServer.livenessProbe.periodSeconds=15 \
  --wait --timeout 5m

kubectl apply -f "$VAGRANT_DIR/01-argocd/argocd-project-platform.yaml"
kubectl apply -f "$VAGRANT_DIR/01-argocd/argocd-project-apps.yaml"

ARGOCD_PASS="SuperAdmin@123"
echo "  ArgoCD: https://192.168.56.10:30443 | admin / $ARGOCD_PASS"

# ── GitOps Repository (served by git daemon for ArgoCD) ───────────────────
log "Phase 2b: GitOps Repository"

# Create bare repo and push initial content
mkdir -p /opt/gitops-repo.git
cd /opt/gitops-repo.git
git init --bare
git config core.sharedRepository world

TMPDIR=$(mktemp -d)
cd "$TMPDIR"
git init
git config user.email "platform@lab.local"
git config user.name "Platform Lab"
cp -r /vagrant/03-gitops-repo/* .
git add -A
git commit -m "Initial gitops content"
git remote add origin /opt/gitops-repo.git
git push origin master
cd /
rm -rf "$TMPDIR"

# Ensure all repo files are owned by root (daemon runs as root)
chown -R root:root /opt/gitops-repo.git
chmod -R a+rwX /opt/gitops-repo.git
git config --global --add safe.directory /opt/gitops-repo.git

# Start git daemon (read/write, lab only — runs as root to avoid ownership issues)
cat > /etc/systemd/system/git-daemon.service <<'UNIT'
[Unit]
Description=Git Daemon for ArgoCD
After=network.target

[Service]
ExecStart=/usr/bin/git daemon --reuseaddr --base-path=/opt --export-all --enable=receive-pack --verbose /opt
Restart=always

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable git-daemon
systemctl start git-daemon

# Register repo in ArgoCD
kubectl apply -f - <<REPO
apiVersion: v1
kind: Secret
metadata:
  name: gitops-repo
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: git://192.168.56.10/gitops-repo.git
REPO

# Apply ArgoCD Applications
kubectl apply -f "$VAGRANT_DIR/03-gitops-repo/platform/argocd-apps.yaml"
echo "  GitOps repo: git://192.168.56.10/gitops-repo.git"

wait_for_stable "ArgoCD"

# ── Phase 3: Kyverno ──────────────────────────────────────────────────────
log "Phase 3: Kyverno"
helm repo add kyverno https://kyverno.github.io/kyverno/ 2>/dev/null || true
helm repo update kyverno

helm upgrade --install kyverno kyverno/kyverno \
  --namespace kyverno --create-namespace \
  --set admissionController.replicas=1 \
  --set backgroundController.replicas=1 \
  --set cleanupController.replicas=1 \
  --set reportsController.replicas=1 \
  --wait --timeout 5m

sleep 10
kubectl apply -f "$VAGRANT_DIR/04-kyverno-policies/"

wait_for_stable "Kyverno"

# ── Phase 4: Monitoring ───────────────────────────────────────────────────
log "Phase 4: Monitoring (Prometheus + Grafana + Loki)"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>/dev/null || true
helm repo add grafana https://grafana.github.io/helm-charts 2>/dev/null || true
helm repo update prometheus-community grafana

helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --set grafana.adminPassword=SuperAdmin@123 \
  --set grafana.service.type=NodePort \
  --set grafana.service.nodePort=30300 \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set-json 'prometheus.prometheusSpec.serviceMonitorNamespaceSelector={}' \
  --set prometheus.service.type=NodePort \
  --set prometheus.service.nodePort=30090 \
  --wait --timeout 10m

helm upgrade --install loki grafana/loki-stack \
  --namespace monitoring \
  --set grafana.enabled=false \
  --set loki.persistence.enabled=false \
  --wait --timeout 5m

kubectl apply -f "$VAGRANT_DIR/05-monitoring/grafana/dashboards/"

wait_for_stable "Monitoring"

# ── Phase 5: Seed Sample App Image ────────────────────────────────────────
log "Phase 5: Sample Application"
if [ -f "$VAGRANT_DIR/07-sample-app/claims-processor.tar" ]; then
  echo "Importing pre-built container image..."
  ctr --address /run/k3s/containerd/containerd.sock -n k8s.io images import "$VAGRANT_DIR/07-sample-app/claims-processor.tar"

  # Update the gitops repo with the built tag so ArgoCD deploys it
  IMAGE_TAG=$(cat "$VAGRANT_DIR/07-sample-app/image-tag.txt" 2>/dev/null || echo "1.0.0")
  TMPDIR=$(mktemp -d)
  git clone /opt/gitops-repo.git "$TMPDIR"
  cd "$TMPDIR"
  git config user.email "platform@lab.local"
  git config user.name "Platform Lab"
  for ENV in dev staging production; do
    sed -i "s/newTag:.*/newTag: \"$IMAGE_TAG\"/" apps/claims-processor/overlays/$ENV/kustomization.yaml
  done
  git add -A
  git commit -m "chore: set claims-processor image tag to $IMAGE_TAG" || true
  git push origin master || true
  cd /
  rm -rf "$TMPDIR"
  echo "  GitOps repo updated — ArgoCD will deploy claims-processor:$IMAGE_TAG"
else
  echo "  No pre-built image found. ArgoCD apps will remain pending until CI builds the first image."
fi

# ── Summary ───────────────────────────────────────────────────────────────
log "Platform Deployment Complete!"
echo "  Components:"
echo "    ✓ RKE2 + Rancher     https://192.168.56.10  (admin / SuperAdmin@123)"
echo "    ✓ ArgoCD             https://192.168.56.10:30443  (admin / $ARGOCD_PASS)"
echo "    ✓ Grafana            http://192.168.56.10:30300   (admin / SuperAdmin@123)"
echo "    ✓ Prometheus         http://192.168.56.10:30090"
echo "    ✓ Kyverno            (4 policies active)"
echo "    ✓ cert-manager       (installed with Rancher)"
echo "    ✓ TeamCity           http://192.168.56.30:8111"
echo ""
echo "  Cluster status:"
kubectl get nodes -o wide
echo ""
kubectl get pods -A --field-selector=status.phase!=Running 2>/dev/null | head -20 || echo "  All pods running"

# ── Save credentials to shared folder for vagrant up summary ──────────────
cat > /vagrant/scripts/.platform-credentials <<CREDS
╔═══════════════════════════════════════════════════════════════════╗
║                      Platform Credentials                       ║
╠═══════════════════════════════════════════════════════════════════╣
║                                                                   ║
║  Rancher:      https://localhost:8443                             ║
║                User: admin       Password: SuperAdmin@123         ║
║                                                                   ║
║  ArgoCD:       https://localhost:30443                            ║
║                User: admin       Password: $ARGOCD_PASS           ║
║                                                                   ║
║  TeamCity:     http://localhost:8111                              ║
║                User: admin       Password: SuperAdmin@123           ║
║                                                                   ║
║  Grafana:      http://localhost:30300                             ║
║                User: admin       Password: SuperAdmin@123            ║
║                                                                   ║
║  Prometheus:   http://localhost:30090          (no auth)          ║
║                                                                   ║
║  Sample App:   http://localhost:30080          (no auth)          ║
║                                                                   ║
╚═══════════════════════════════════════════════════════════════════╝
CREDS
