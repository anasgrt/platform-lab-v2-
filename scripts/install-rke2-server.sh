#!/usr/bin/env bash
# =============================================================================
# install-rke2-server.sh — RKE2 Server + Rancher Installation
# =============================================================================
set -euo pipefail

NODE_IP="${NODE_IP:-192.168.56.10}"
RKE2_VERSION="${RKE2_VERSION:-v1.35.3+rke2r1}"
RANCHER_VERSION="${RANCHER_VERSION:-2.14.0}"

echo "============================================"
echo " Installing RKE2 Server ${RKE2_VERSION}"
echo " Node IP: ${NODE_IP}"
echo "============================================"

# ── Install RKE2 Server ───────────────────────────────────────────────────
curl -sfL https://get.rke2.io | INSTALL_RKE2_VERSION="${RKE2_VERSION}" sh -

# ── Configure RKE2 ────────────────────────────────────────────────────────
mkdir -p /etc/rancher/rke2

cat > /etc/rancher/rke2/config.yaml <<EOF
# RKE2 Server Configuration
node-ip: "${NODE_IP}"
bind-address: "${NODE_IP}"
advertise-address: "${NODE_IP}"

# TLS SANs so kubectl works from host and other VMs
tls-san:
  - "${NODE_IP}"
  - "rke2-server"
  - "127.0.0.1"
  - "localhost"

# Write kubeconfig with correct IP (not 127.0.0.1)
node-external-ip: "${NODE_IP}"

# Disable built-in ingress (we'll install our own or use NodePort)
# disable:
#   - rke2-ingress-nginx
EOF

# ── Configure Canal/Flannel to use correct network interface ───────────────
# VirtualBox VMs have eth0 (NAT 10.0.2.15) and eth1 (host-only 192.168.56.x).
# Flannel VXLAN defaults to eth0, which breaks cross-node pod networking.
mkdir -p /var/lib/rancher/rke2/server/manifests
cat > /var/lib/rancher/rke2/server/manifests/rke2-canal-config.yaml <<EOF
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: rke2-canal
  namespace: kube-system
spec:
  valuesContent: |-
    flannel:
      iface: eth1
EOF

# ── Start RKE2 ────────────────────────────────────────────────────────────
echo "Starting RKE2 server (this takes 2-3 minutes)..."
systemctl enable rke2-server.service
systemctl start rke2-server.service

# Wait for RKE2 to be ready
echo "Waiting for RKE2 to initialize..."
timeout 180 bash -c 'until /var/lib/rancher/rke2/bin/kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml get nodes 2>/dev/null; do sleep 5; done'

# ── Set up kubectl for root and vagrant users ──────────────────────────────
mkdir -p /root/.kube
cp /etc/rancher/rke2/rke2.yaml /root/.kube/config
chmod 600 /root/.kube/config
# Replace 127.0.0.1 with node IP so it works from other VMs
sed -i "s/127.0.0.1/${NODE_IP}/g" /root/.kube/config

# Symlink kubectl and related tools
ln -sf /var/lib/rancher/rke2/bin/kubectl /usr/local/bin/kubectl
ln -sf /var/lib/rancher/rke2/bin/ctr /usr/local/bin/ctr

# Set up for vagrant user
mkdir -p /home/vagrant/.kube
cp /root/.kube/config /home/vagrant/.kube/config
chown -R vagrant:vagrant /home/vagrant/.kube
chmod 600 /home/vagrant/.kube/config

# Set KUBECONFIG in profile
echo 'export KUBECONFIG=/home/vagrant/.kube/config' >> /home/vagrant/.bashrc
echo 'export PATH=$PATH:/var/lib/rancher/rke2/bin' >> /home/vagrant/.bashrc
echo 'alias k=kubectl' >> /home/vagrant/.bashrc
echo 'source <(kubectl completion bash)' >> /home/vagrant/.bashrc
echo 'complete -o default -F __start_kubectl k' >> /home/vagrant/.bashrc

# ── Save node token for agents ─────────────────────────────────────────────
echo "Saving node token for agent registration..."
cp /var/lib/rancher/rke2/server/node-token /vagrant/scripts/.node-token
chmod 644 /vagrant/scripts/.node-token

# ── Copy kubeconfig to shared folder (for TeamCity VM) ─────────────────────
cp /root/.kube/config /vagrant/scripts/.kubeconfig
chmod 644 /vagrant/scripts/.kubeconfig

# ── Create platform namespaces ─────────────────────────────────────────────
echo "Creating platform namespaces..."
export KUBECONFIG=/root/.kube/config
for ns in argocd monitoring kyverno cert-manager dev staging production; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done

kubectl label namespace dev environment=dev --overwrite
kubectl label namespace staging environment=staging --overwrite
kubectl label namespace production environment=production --overwrite

# ── Install Rancher ────────────────────────────────────────────────────────
echo ""
echo "Installing Rancher ${RANCHER_VERSION}..."
helm repo add rancher-latest https://releases.rancher.com/server-charts/latest 2>/dev/null || true
helm repo add jetstack https://charts.jetstack.io 2>/dev/null || true
helm repo update

# cert-manager (required by Rancher)
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --set crds.enabled=true \
  --wait --timeout 3m

# Wait for ingress-nginx admission webhook to be ready (prevents Rancher install failure)
echo "Waiting for ingress-nginx admission webhook..."
timeout 120 bash -c 'until kubectl get endpoints -n kube-system rke2-ingress-nginx-controller-admission -o jsonpath="{.subsets[0].addresses}" 2>/dev/null | grep -q "ip"; do sleep 5; done'
echo "Ingress-nginx webhook ready."

# Rancher
helm upgrade --install rancher rancher-latest/rancher \
  --namespace cattle-system \
  --create-namespace \
  --set hostname="${NODE_IP}.sslip.io" \
  --set bootstrapPassword=SuperAdmin@123 \
  --set replicas=1 \
  --set ingress.tls.source=rancher \
  --version "${RANCHER_VERSION}" \
  --wait --timeout 5m || echo "Rancher install may take extra time to settle..."

# Create an additional Ingress so Rancher is accessible via localhost port-forward
kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: rancher-localhost
  namespace: cattle-system
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
    nginx.ingress.kubernetes.io/backend-protocol: "HTTPS"
spec:
  ingressClassName: nginx
  rules:
  - host: localhost
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: rancher
            port:
              number: 443
  tls:
  - hosts:
    - localhost
    secretName: tls-rancher-ingress
EOF

# ── Verify ─────────────────────────────────────────────────────────────────
echo ""
echo "============================================"
echo " RKE2 Server + Rancher installed!"
echo ""
echo " Node status:"
kubectl get nodes -o wide
echo ""
echo " Rancher URL: https://${NODE_IP}.sslip.io"
echo " Bootstrap password: SuperAdmin@123"
echo ""
echo " KUBECONFIG available at: /vagrant/scripts/.kubeconfig"
echo "============================================"
