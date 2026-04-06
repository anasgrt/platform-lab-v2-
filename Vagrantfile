# -*- mode: ruby -*-
# vi: set ft=ruby :
# =============================================================================
# Platform Engineering Lab — Vagrantfile
# Creates: RKE2 server + agent + TeamCity server
# =============================================================================

# ── Configuration ──────────────────────────────────────────────────────────
RKE2_VERSION   = "v1.35.3+rke2r1"
RANCHER_VERSION = "2.14.0"
BOX_IMAGE      = "bento/ubuntu-24.04"
BOX_VERSION    = "202502.21.0"
NETWORK_PREFIX = "192.168.56"

Vagrant.configure("2") do |config|
  config.vm.box = BOX_IMAGE
  config.vm.box_version = BOX_VERSION
  config.vm.box_check_update = false

  # ── Common provisioning for all nodes ───────────────────────────────────
  config.vm.provision "shell", inline: <<-SHELL
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    export NEEDRESTART_MODE=a

    # Wait for any boot-time apt locks (unattended-upgrades) to release
    echo "Waiting for apt locks to clear..."
    while fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
      sleep 3
    done

    # Stop unattended-upgrades so it doesn't grab the lock again mid-provision
    systemctl stop unattended-upgrades 2>/dev/null || true
    systemctl disable unattended-upgrades 2>/dev/null || true

    # Disable swap (K8s requirement)
    swapoff -a
    sed -i '/ swap / s/^/#/' /etc/fstab

    # Load kernel modules
    cat > /etc/modules-load.d/k8s.conf <<EOF
br_netfilter
overlay
EOF
    modprobe br_netfilter
    modprobe overlay

    # Sysctl for K8s networking
    cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
    sysctl --system > /dev/null 2>&1

    # Fix DNS — systemd-resolved can be unreliable in VMs
    mkdir -p /etc/systemd/resolved.conf.d
    cat > /etc/systemd/resolved.conf.d/dns.conf <<EOF
[Resolve]
DNS=8.8.8.8 1.1.1.1
FallbackDNS=8.8.4.4 1.0.0.1
EOF
    systemctl restart systemd-resolved 2>/dev/null || true

    # Wait until DNS actually works before proceeding
    echo "Waiting for DNS resolution..."
    for i in $(seq 1 30); do
      if host github.com >/dev/null 2>&1 || nslookup github.com >/dev/null 2>&1; then
        echo "  DNS is working"
        break
      fi
      sleep 2
    done

    # Common packages
    apt-get update -qq
    apt-get install -y -qq curl wget apt-transport-https ca-certificates \
      software-properties-common jq bash-completion > /dev/null 2>&1

    # Install Helm
    if ! command -v helm &>/dev/null; then
      curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash > /dev/null 2>&1
    fi

    # kubectl alias for all users
    echo "alias k=kubectl" >> /home/vagrant/.bashrc
    echo "alias k=kubectl" >> /root/.bashrc

    # Red prompt for root
    echo 'export PS1="\\[\\e[31m\\]\\u@\\h:\\w# \\[\\e[0m\\]"' >> /root/.bashrc

    # ── Lab SSH key for TeamCity agent → RKE2 node access ──────────────
    # Generate once (first VM), reuse via shared /vagrant folder
    if [ ! -f /vagrant/.lab-ssh/id_ed25519 ]; then
      mkdir -p /vagrant/.lab-ssh
      ssh-keygen -t ed25519 -f /vagrant/.lab-ssh/id_ed25519 -N "" -C "teamcity-agent@lab"
      chmod 600 /vagrant/.lab-ssh/id_ed25519
      chmod 644 /vagrant/.lab-ssh/id_ed25519.pub
    fi

    # Allow this key to SSH as root on every node
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    cat /vagrant/.lab-ssh/id_ed25519.pub >> /root/.ssh/authorized_keys
    sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
  SHELL

  # ════════════════════════════════════════════════════════════════════════
  # RKE2 SERVER NODE
  # ════════════════════════════════════════════════════════════════════════
  config.vm.define "rke2-server", primary: true do |server|
    server.vm.hostname = "rke2-server"
    server.vm.network "private_network", ip: "#{NETWORK_PREFIX}.10"

    # Port forwards for platform access
    server.vm.network "forwarded_port", guest: 443,   host: 8443,  host_ip: "127.0.0.1"  # Rancher
    server.vm.network "forwarded_port", guest: 30443, host: 30443, host_ip: "127.0.0.1"  # ArgoCD
    server.vm.network "forwarded_port", guest: 30300, host: 30300, host_ip: "127.0.0.1"  # Grafana
    server.vm.network "forwarded_port", guest: 30080, host: 30080, host_ip: "127.0.0.1"  # Sample app
    server.vm.network "forwarded_port", guest: 30090, host: 30090, host_ip: "127.0.0.1"  # Prometheus

    server.vm.provider "virtualbox" do |vb|
      vb.name   = "platform-lab-rke2-server"
      vb.cpus   = 4
      vb.memory = 8192
    end

    server.vm.provision "shell", path: "scripts/install-rke2-server.sh",
      env: {
        "RKE2_VERSION"   => RKE2_VERSION,
        "NODE_IP"        => "#{NETWORK_PREFIX}.10",
        "RANCHER_VERSION" => RANCHER_VERSION
      }

    # Deploy platform components (ArgoCD, Kyverno, Monitoring, etc.)
    server.vm.provision "shell", path: "scripts/deploy-platform.sh"
  end

  # ════════════════════════════════════════════════════════════════════════
  # RKE2 AGENT NODE
  # ════════════════════════════════════════════════════════════════════════
  config.vm.define "rke2-agent-1" do |agent|
    agent.vm.hostname = "rke2-agent-1"
    agent.vm.network "private_network", ip: "#{NETWORK_PREFIX}.11"

    agent.vm.provider "virtualbox" do |vb|
      vb.name   = "platform-lab-rke2-agent-1"
      vb.cpus   = 2
      vb.memory = 4096
    end

    agent.vm.provision "shell", path: "scripts/install-rke2-agent.sh",
      env: {
        "RKE2_VERSION" => RKE2_VERSION,
        "SERVER_IP"    => "#{NETWORK_PREFIX}.10",
        "NODE_IP"      => "#{NETWORK_PREFIX}.11"
      }
  end

  # ════════════════════════════════════════════════════════════════════════
  # TEAMCITY SERVER
  # ════════════════════════════════════════════════════════════════════════
  config.vm.define "teamcity" do |tc|
    tc.vm.hostname = "teamcity"
    tc.vm.network "private_network", ip: "#{NETWORK_PREFIX}.30"
    tc.vm.network "forwarded_port", guest: 8111, host: 8111, host_ip: "127.0.0.1"

    tc.vm.provider "virtualbox" do |vb|
      vb.name   = "platform-lab-teamcity"
      vb.cpus   = 2
      vb.memory = 4096
    end

    tc.vm.provision "shell", path: "scripts/install-teamcity.sh",
      env: {
        "RKE2_SERVER_IP" => "#{NETWORK_PREFIX}.10"
      }

    # Automated TeamCity first-time setup (license, admin, project, Kotlin DSL)
    tc.vm.provision "ansible_local" do |ansible|
      ansible.playbook          = "09-ansible/playbooks/setup-teamcity-project.yaml"
      ansible.inventory_path    = "09-ansible/inventory-local.ini"
      ansible.limit             = "all"
      ansible.provisioning_path = "/vagrant"
    end

    # Print platform credentials at the very end of vagrant up
    tc.trigger.after :up do |trigger|
      trigger.info = "Displaying platform credentials..."
      trigger.run = {
        inline: "bash -c 'if [ -f scripts/.platform-credentials ]; then cat scripts/.platform-credentials; else echo \"Credentials not yet available — run: vagrant ssh rke2-server -c \\\"sudo /vagrant/scripts/deploy-platform.sh\\\"\"; fi'"
      }
    end
  end
end
