# Platform Engineering Lab v2 — RKE2 + Rancher + TeamCity + Python

## Overview

A complete, deployable Internal Developer Platform running on:
- **RKE2/Rancher** Kubernetes cluster (via Vagrant)
- **TeamCity** CI/CD (Kotlin DSL pipeline-as-code)
- **Python Flask** sample microservice
- **ArgoCD** GitOps, **Kyverno**, **Prometheus/Grafana/Loki**, **cert-manager**

## Prerequisites

- Vagrant 2.4+ (`brew install vagrant` / `apt install vagrant`)
- VirtualBox 7.x or libvirt
- 12 GB+ free RAM (VMs use ~10 GB total)
- 40 GB free disk

## Quick Start

```bash
# 1. Create the entire environment
vagrant up

# 2. After VMs are up (~15 minutes), deploy platform components
vagrant ssh rke2-server -c "sudo /vagrant/scripts/deploy-platform.sh"

# 3. Access services
# Rancher:   https://192.168.56.10
# TeamCity:  http://192.168.56.30:8111
# ArgoCD:    https://192.168.56.10:30443
# Grafana:   http://192.168.56.10:30300
```

## VM Layout

| VM | IP | Role | Resources |
|----|-----|------|-----------|
| rke2-server | 192.168.56.10 | RKE2 server + Rancher + platform components | 4 CPU, 6 GB |
| rke2-agent-1 | 192.168.56.11 | RKE2 agent (workloads) | 2 CPU, 4 GB |
| teamcity | 192.168.56.30 | TeamCity server + build agent | 2 CPU, 4 GB |

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│              Developer Interface                         │
│   TeamCity Kotlin DSL │ create-service.sh CLI             │
├─────────────────────────────────────────────────────────┤
│              Orchestration                               │
│        TeamCity (CI/CD) │ ArgoCD (GitOps)                 │
├─────────────────────────────────────────────────────────┤
│              Infrastructure                              │
│   cert-manager │ Kyverno │ Prometheus/Grafana/Loki        │
├─────────────────────────────────────────────────────────┤
│              RKE2 / Rancher                              │
│          rke2-server │ rke2-agent-1                       │
└─────────────────────────────────────────────────────────┘
        TeamCity Server (192.168.56.30:8111)
```

## Testing the Full Flow

```bash
# Generate a new Python service
./08-service-template/create-service.sh --name order-service --team payments

# Build the sample app image on TeamCity
vagrant ssh teamcity -c "cd /opt/sample-app && docker build -t claims-processor:1.0.0 ."

# Import image to RKE2
vagrant ssh rke2-server -c "sudo ctr -n k8s.io images import /vagrant/07-sample-app/claims-processor.tar"

# Deploy via Helm
vagrant ssh rke2-server -c "sudo helm upgrade --install claims-processor /vagrant/07-sample-app/helm-chart -n dev"

# Test
vagrant ssh rke2-server -c "curl http://localhost:30080/healthz"
```
