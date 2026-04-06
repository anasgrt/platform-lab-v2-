#!/usr/bin/env bash
# =============================================================================
# install-teamcity.sh — TeamCity Server + Build Agent
# =============================================================================
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

RKE2_SERVER_IP="${RKE2_SERVER_IP:-192.168.56.10}"
TC_VERSION="2025.11.3"

echo "============================================"
echo " Installing TeamCity ${TC_VERSION}"
echo "============================================"

# ── Install Docker ─────────────────────────────────────────────────────────
echo "Installing Docker..."
curl -fsSL https://get.docker.com | sh > /dev/null 2>&1
usermod -aG docker vagrant
systemctl enable docker
systemctl start docker

# ── Install Python 3.12 (for build agent) ─────────────────────────────────
echo "Installing Python 3.12..."
apt-get install -y -qq python3 python3-pip python3-venv > /dev/null 2>&1

# ── Install kubectl (for deployments from TeamCity) ────────────────────────
echo "Installing kubectl..."
ARCH=$(dpkg --print-architecture)  # amd64 or arm64
for i in $(seq 1 5); do
  curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.35.3/bin/linux/${ARCH}/kubectl" && break
  echo "  kubectl download attempt $i failed, retrying in 10s..."
  sleep 10
done
chmod +x /usr/local/bin/kubectl

# Copy kubeconfig from RKE2 server
echo "Waiting for kubeconfig from RKE2 server..."
timeout 300 bash -c "until [ -f /vagrant/scripts/.kubeconfig ]; do sleep 5; done"
mkdir -p /home/vagrant/.kube /root/.kube
cp /vagrant/scripts/.kubeconfig /home/vagrant/.kube/config
cp /vagrant/scripts/.kubeconfig /root/.kube/config
chown -R vagrant:vagrant /home/vagrant/.kube
echo 'export KUBECONFIG=/home/vagrant/.kube/config' >> /home/vagrant/.bashrc

# ── Install Helm ───────────────────────────────────────────────────────────
if ! command -v helm &>/dev/null; then
  for i in $(seq 1 5); do
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash > /dev/null 2>&1 && break
    echo "  Helm install attempt $i failed, retrying in 10s..."
    sleep 10
  done
fi

# ── Create TeamCity directories ────────────────────────────────────────────
mkdir -p /opt/teamcity/{data,logs,agent/conf}
chown -R 1000:1000 /opt/teamcity/data /opt/teamcity/logs /opt/teamcity/agent

# ── Run TeamCity Server via Docker ─────────────────────────────────────────
echo "Starting TeamCity Server..."
docker run -d \
  --name teamcity-server \
  --restart unless-stopped \
  -p 8111:8111 \
  -v /opt/teamcity/data:/data/teamcity_server/datadir \
  -v /opt/teamcity/logs:/opt/teamcity/logs \
  -v /opt/sample-app:/opt/sample-app \
  -e TEAMCITY_SERVER_OPTS="-Xmx1g" \
  jetbrains/teamcity-server:${TC_VERSION}

# ── Run TeamCity Build Agent ───────────────────────────────────────────────
echo "Starting TeamCity Build Agent..."
DOCKER_GID=$(stat -c '%g' /var/run/docker.sock)

# Prepare SSH keys for agent → RKE2 node access (generated in common provisioning)
mkdir -p /opt/teamcity/agent/ssh
if [ -f /vagrant/.lab-ssh/id_ed25519 ]; then
  cp /vagrant/.lab-ssh/id_ed25519 /opt/teamcity/agent/ssh/id_ed25519
  cp /vagrant/.lab-ssh/id_ed25519.pub /opt/teamcity/agent/ssh/id_ed25519.pub
  printf "Host *\n  StrictHostKeyChecking no\n  UserKnownHostsFile /dev/null\n" > /opt/teamcity/agent/ssh/config
  chown -R 1000:1000 /opt/teamcity/agent/ssh
  chmod 700 /opt/teamcity/agent/ssh
  chmod 600 /opt/teamcity/agent/ssh/id_ed25519
  chmod 644 /opt/teamcity/agent/ssh/id_ed25519.pub
  chmod 644 /opt/teamcity/agent/ssh/config
fi

# Prepare kubeconfig for buildagent user
mkdir -p /opt/teamcity/agent/kube
if [ -f /home/vagrant/.kube/config ]; then
  cp /home/vagrant/.kube/config /opt/teamcity/agent/kube/config
  chown 1000:1000 /opt/teamcity/agent/kube/config
  chmod 600 /opt/teamcity/agent/kube/config
fi

docker run -d \
  --name teamcity-agent \
  --restart unless-stopped \
  -e SERVER_URL="http://teamcity-server:8111" \
  -e DOCKER_IN_DOCKER=start \
  -v /opt/teamcity/agent/conf:/data/teamcity_agent/conf \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --group-add "$DOCKER_GID" \
  -v /opt/teamcity/agent/ssh:/home/buildagent/.ssh:ro \
  -v /opt/teamcity/agent/kube:/home/buildagent/.kube:ro \
  -v /usr/local/bin/kubectl:/usr/local/bin/kubectl:ro \
  -v /home/vagrant/.kube:/root/.kube:ro \
  -v /opt/sample-app:/opt/sample-app \
  --link teamcity-server:teamcity-server \
  jetbrains/teamcity-agent:${TC_VERSION}

# Install extra tools in the agent container (jq for JSON parsing in build steps)
echo "Installing extra tools in agent container..."
sleep 5  # Wait for container to start
docker exec -u root teamcity-agent bash -c \
  'apt-get update -qq && apt-get install -y -qq jq > /dev/null 2>&1'

# ── Copy sample app to this VM for building ────────────────────────────────
if [ -d /vagrant/07-sample-app ]; then
  echo "Copying sample app for local builds..."
  mkdir -p /opt/sample-app
  cp -a /vagrant/07-sample-app/. /opt/sample-app/
  cd /opt/sample-app
  git init -b master
  git config user.email "platform@lab.local"
  git config user.name "Platform Lab"
  git config receive.denyCurrentBranch ignore
  git add -A
  git commit -m "Initial commit — claims-processor"
  chown -R vagrant:vagrant /opt/sample-app
fi

echo ""
echo "============================================"
echo " TeamCity installed!"
echo ""
echo " Server URL:  http://192.168.56.30:8111"
echo " Status:      Initializing (takes 1-2 minutes)"
echo ""
echo " First-time setup:"
echo "   1. Open http://192.168.56.30:8111"
echo "   2. Accept license, choose Internal DB"
echo "   3. Create admin account"
echo "   4. Authorize the build agent"
echo ""
echo " Build agent has access to:"
echo "   - Docker (for image builds)"
echo "   - kubectl (for K8s deployments)"
echo "   - Python 3.12 + pip (for Python builds)"
echo "   - Helm (for Helm deployments)"
echo "============================================"
