#!/usr/bin/env bash
# =============================================================================
# install-rke2-agent.sh — RKE2 Agent (Worker) Node
# =============================================================================
set -euo pipefail

SERVER_IP="${SERVER_IP:-192.168.56.10}"
NODE_IP="${NODE_IP:-192.168.56.11}"
RKE2_VERSION="${RKE2_VERSION:-v1.35.3+rke2r1}"

echo "============================================"
echo " Installing RKE2 Agent ${RKE2_VERSION}"
echo " Server: ${SERVER_IP} | Node: ${NODE_IP}"
echo "============================================"

# Wait for server token to be available
echo "Waiting for server node token..."
timeout 300 bash -c "until [ -f /vagrant/scripts/.node-token ]; do sleep 5; done"
NODE_TOKEN=$(cat /vagrant/scripts/.node-token)

# ── Install RKE2 Agent ────────────────────────────────────────────────────
curl -sfL https://get.rke2.io | INSTALL_RKE2_TYPE="agent" INSTALL_RKE2_VERSION="${RKE2_VERSION}" sh -

# ── Configure ──────────────────────────────────────────────────────────────
mkdir -p /etc/rancher/rke2

cat > /etc/rancher/rke2/config.yaml <<EOF
server: https://${SERVER_IP}:9345
token: ${NODE_TOKEN}
node-ip: "${NODE_IP}"
node-external-ip: "${NODE_IP}"
EOF

# ── Start ──────────────────────────────────────────────────────────────────
echo "Starting RKE2 agent..."
systemctl enable rke2-agent.service
systemctl start rke2-agent.service

# ── Set up kubectl (using server's kubeconfig) ─────────────────────────────
echo "Waiting for kubeconfig from server..."
timeout 120 bash -c "until [ -f /vagrant/scripts/.kubeconfig ]; do sleep 5; done"
mkdir -p /home/vagrant/.kube
cp /vagrant/scripts/.kubeconfig /home/vagrant/.kube/config
chown -R vagrant:vagrant /home/vagrant/.kube

ln -sf /var/lib/rancher/rke2/bin/kubectl /usr/local/bin/kubectl 2>/dev/null || true
echo 'export KUBECONFIG=/home/vagrant/.kube/config' >> /home/vagrant/.bashrc

echo ""
echo "============================================"
echo " RKE2 Agent node joined the cluster!"
echo "============================================"
