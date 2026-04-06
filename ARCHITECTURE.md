# Platform Engineering Lab v2 — Architecture & Flow

## What Is This?

This codebase is a **complete Internal Developer Platform (IDP)** — a self-contained lab environment that provisions infrastructure, deploys platform services, enforces policies, and provides a golden path for developer teams to ship microservices safely. Everything runs locally via Vagrant VMs.

---

## 1. The Big Picture

```
┌──────────────────────────────────────────────────────────────────────────────┐
│                     DEVELOPER'S LAPTOP (Host Machine)                       │
│                                                                              │
│   Vagrantfile orchestrates three VMs on a private network (192.168.56.0/24)  │
│                                                                              │
│   ┌─────────────────────┐ ┌─────────────────────┐ ┌──────────────────────┐   │
│   │ rke2-server          │ │ rke2-agent-1         │ │ teamcity             │   │
│   │ 192.168.56.10        │ │ 192.168.56.11        │ │ 192.168.56.30        │   │
│   │                      │ │                      │ │                      │   │
│   │ • RKE2 control plane │ │ • RKE2 worker node   │ │ • TeamCity Server    │   │
│   │ • Rancher            │ │ • Runs app pods      │ │   (Docker container) │   │
│   │ • ArgoCD             │ │                      │ │ • TeamCity Agent     │   │
│   │ • Kyverno            │ │                      │ │   (Docker container) │   │
│   │ • Prometheus/Grafana │ │                      │ │ • Docker engine      │   │
│   │ • Loki               │ │                      │ │ • kubectl + helm     │   │
│   │ • cert-manager       │ │                      │ │ • Sample app repo    │   │
│   └──────────┬───────────┘ └──────────┬───────────┘ └──────────┬───────────┘   │
│              │                        │                        │               │
│              │  RKE2 token via        │  Joins cluster         │               │
│              │  /vagrant/scripts/     │  via port 9345         │               │
│              │  .node-token           │                        │               │
│              └───────────┬────────────┘                        │               │
│                          │                                     │               │
│                          │  Kubeconfig shared via              │               │
│                          │  /vagrant/scripts/.kubeconfig ──────┘               │
└──────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. Provisioning Flow (What Happens on `vagrant up`)

This is the chronological sequence of events when you run `vagrant up`:

```
vagrant up
     │
     ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 0 — Common Provisioning (all 3 VMs)              │
│                                                         │
│  • Disable swap (K8s requirement)                       │
│  • Load kernel modules (br_netfilter, overlay)          │
│  • Set sysctl for K8s networking                        │
│  • Fix DNS resolvers (8.8.8.8, 1.1.1.1)                │
│  • Install: curl, wget, jq, helm                       │
│  • Set up kubectl alias (k=kubectl)                     │
└────────────────────────┬────────────────────────────────┘
                         │
          ┌──────────────┼──────────────┐
          ▼              ▼              ▼
   ┌─────────────┐ ┌─────────────┐ ┌──────────────┐
   │ rke2-server  │ │ rke2-agent  │ │ teamcity     │
   │              │ │             │ │              │
   │ install-     │ │ install-    │ │ install-     │
   │ rke2-        │ │ rke2-       │ │ teamcity.sh  │
   │ server.sh    │ │ agent.sh    │ │              │
   └──────┬───────┘ └──────┬──────┘ └──────┬───────┘
          │                │               │
          ▼                │               │
   Install RKE2            │               │
   server, start           │               │
   control plane           │               │
          │                │               │
          ▼                │               │
   Save node-token ────────┘               │
   to /vagrant/                            │
          │                                │
          ▼                                │
   Install Rancher                         │
   + cert-manager                          │
          │                                │
          ▼                                │
   Save kubeconfig ────────────────────────┘
   to /vagrant/       Agent reads       TeamCity reads
          │           token, joins      kubeconfig, gets
          ▼           cluster           cluster access
   deploy-platform.sh
   (see Phase 1–5 below)
```

---

## 3. Platform Deployment Phases (`deploy-platform.sh`)

Once RKE2 + Rancher is up, the platform stack is deployed in order:

```
deploy-platform.sh
          │
          ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 1 — Cluster Configuration                        │
│                                                         │
│ 03-gitops-repo/cluster-config/                          │
│ ├── namespaces/environments.yaml                        │
│ │   → Creates: dev, staging, production namespaces      │
│ │   → ResourceQuota + LimitRange per namespace          │
│ ├── rbac/developer-roles.yaml                           │
│ │   → dev: full write access                            │
│ │   → staging: read + deploy                            │
│ │   → production: read-only (GitOps deploys only)       │
│ └── network-policies/default-deny.yaml                  │
│     → Default-deny ingress in all app namespaces        │
└────────────────────────┬────────────────────────────────┘
                         ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 2 — ArgoCD (GitOps Controller)                   │
│                                                         │
│ • Helm install argo/argo-cd in argocd namespace         │
│ • Exposed via NodePort :30443                           │
│ • Two AppProjects created:                              │
│   ├── "platform" — deploys to monitoring, kyverno,      │
│   │    cert-manager, kube-system (cluster perms)        │
│   └── "apps" — deploys to dev, staging, production      │
│        (namespaced resources only)                      │
└────────────────────────┬────────────────────────────────┘
                         ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 3 — Kyverno (Policy Engine)                      │
│                                                         │
│ Helm install + 4 ClusterPolicies from 04-kyverno:       │
│ ├── require-app-labels (Audit)                          │
│ │   Must have app.kubernetes.io/name + part-of          │
│ ├── require-resource-limits (Enforce)                   │
│ │   CPU & memory requests + limits required             │
│ ├── block-latest-tag (Enforce in staging/prod)          │
│ │   No :latest tags in staging/production               │
│ └── block-root-containers (Audit)                       │
│     Must set runAsNonRoot: true                         │
└────────────────────────┬────────────────────────────────┘
                         ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 4 — Monitoring Stack                             │
│                                                         │
│ • kube-prometheus-stack (Prometheus + Grafana)           │
│   NodePort :30090 (Prometheus) / :30300 (Grafana)       │
│ • loki-stack (log aggregation)                          │
│ • RED metrics dashboard auto-loaded via ConfigMap       │
│   sidecar (grafana_dashboard: "1" label)                │
│ • ServiceMonitor CRDs enabled cluster-wide              │
└────────────────────────┬────────────────────────────────┘
                         ▼
┌─────────────────────────────────────────────────────────┐
│ PHASE 5 — Sample Application (claims-processor)        │
│                                                         │
│ • Import pre-built container image (if .tar exists)     │
│ • Helm install into dev namespace                       │
│ • Exposed via NodePort :30080                           │
└─────────────────────────────────────────────────────────┘
```

---

## 4. The Developer's Golden Path (Day-2 Flow)

This is how a developer team would use this platform to create and ship a new service:

```
┌───────────────────────────────────────────────────────────────────┐
│ STEP 1: Scaffold a new service                                   │
│                                                                   │
│ $ ./08-service-template/create-service.sh \                       │
│       --name order-service --team payments                        │
│                                                                   │
│ Generates:                                                        │
│ generated-services/order-service/                                 │
│ ├── app.py                    Flask app with /healthz, /readyz    │
│ ├── Dockerfile                Non-root, gunicorn, health checks  │
│ ├── requirements.txt          Flask + Gunicorn + Prometheus client│
│ ├── tests/test_app.py         Pytest stubs                       │
│ ├── .teamcity/settings.kts    Pipeline-as-code (Kotlin DSL)      │
│ ├── helm-chart/               Helm chart with security defaults  │
│ │   ├── Chart.yaml                                                │
│ │   └── values.yaml           runAsNonRoot, resource limits, etc. │
│ └── gitops/                   Kustomize overlays per environment  │
│     ├── dev/kustomization.yaml                                    │
│     ├── staging/kustomization.yaml                                │
│     └── production/kustomization.yaml                             │
└───────────────────────────────┬───────────────────────────────────┘
                                │
                                ▼
┌───────────────────────────────────────────────────────────────────┐
│ STEP 2: Push code → TeamCity CI pipeline runs automatically      │
│                                                                   │
│ The Kotlin DSL pipeline (PythonMicroservicePipeline.kt) defines:  │
│                                                                   │
│ ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌───────────┐          │
│ │ 1. Build │──│ 2. Scan  │──│ 3. Build │──│ 4. Deploy │          │
│ │  & Test  │  │ (Trivy)  │  │  Docker  │  │   to Dev  │          │
│ └──────────┘  └──────────┘  └──────────┘  └─────┬─────┘          │
│                                                  │                │
│ • pip install + pytest    Filesystem +           │                │
│ • Code coverage           image scan             ▼                │
│ • Test results in JUnit                    ┌───────────┐          │
│                                            │ 5. Deploy │          │
│                                            │  Staging  │          │
│                                            └─────┬─────┘          │
│                                                  │                │
│                                                  ▼                │
│                                            ┌───────────┐          │
│                                            │ 6. Deploy │          │
│                                            │   Prod    │          │
│                                            │  manual   │          │
│                                            └───────────┘          │
└───────────────────────────────┬───────────────────────────────────┘
                                │
                                ▼
┌───────────────────────────────────────────────────────────────────┐
│ STEP 3: GitOps deployment via ArgoCD                             │
│                                                                   │
│ TeamCity updates the image tag in gitops overlay:                  │
│   apps/<service>/overlays/dev/kustomization.yaml                  │
│              │                                                    │
│              ▼                                                    │
│ ArgoCD detects the change (polls every 30s)                       │
│              │                                                    │
│              ▼                                                    │
│ ArgoCD syncs the Kustomize manifests to the cluster               │
│              │                                                    │
│              ▼                                                    │
│ Kyverno validates the new deployment:                             │
│   ☑ Has required labels?                                         │
│   ☑ Has resource limits?                                         │
│   ☑ Not using :latest tag? (staging/prod)                        │
│   ☑ Not running as root?                                         │
│              │                                                    │
│              ▼                                                    │
│ Deployment rolls out (if policies pass)                           │
└───────────────────────────────┬───────────────────────────────────┘
                                │
                                ▼
┌───────────────────────────────────────────────────────────────────┐
│ STEP 4: Observability kicks in automatically                     │
│                                                                   │
│ Service exposes /metrics (prometheus_client)                      │
│          │                                                        │
│          ▼                                                        │
│ ServiceMonitor CRD tells Prometheus to scrape the service         │
│          │                                                        │
│          ▼                                                        │
│ Grafana RED dashboard shows:                                      │
│   • Request Rate (req/s)                                          │
│   • Error Rate (%)                                                │
│   • Duration (p50, p95, p99)                                      │
│          │                                                        │
│          ▼                                                        │
│ Loki collects container logs (auto-discovery by label)            │
└───────────────────────────────────────────────────────────────────┘
```

---

## 5. Security & Governance Layers

The platform enforces security at multiple levels — developers don't have to "remember" security, it's built into the path:

```
┌───────────────────────────────────────────────────────────────────┐
│                        SECURITY LAYERS                            │
├───────────────────────────────────────────────────────────────────┤
│                                                                   │
│ Layer 1: Service Template (Shift Left)                            │
│ ──────────────────────────────────────                            │
│ create-service.sh generates services that are secure by default:  │
│   • Dockerfile: USER 1000 (non-root), no privilege escalation      │
│   • Helm values: runAsNonRoot, readOnlyRootFilesystem, drop ALL   │
│   • Resource limits pre-configured                                 │
│   • Required labels pre-set                                       │
│                                                                   │
│ Layer 2: CI Pipeline (Build Time)                                 │
│ ─────────────────────────────────                                 │
│ TeamCity Kotlin DSL pipeline includes:                            │
│   • Trivy filesystem scan (dependency vulnerabilities)             │
│   • Trivy container image scan (image vulnerabilities)            │
│   • Scans must pass before Docker push                            │
│                                                                   │
│ Layer 3: Admission Control (Deploy Time)                          │
│ ────────────────────────────────────────                          │
│ Kyverno ClusterPolicies act as admission webhooks:                │
│   • Block deployments missing labels                              │
│   • Block deployments without resource limits (Enforce)           │
│   • Block :latest tags in staging/production (Enforce)            │
│   • Audit containers running as root                              │
│                                                                   │
│ Layer 4: Network Isolation (Runtime)                              │
│ ────────────────────────────────────                              │
│   • Default-deny ingress in all app namespaces                    │
│   • Per-app NetworkPolicy whitelists only required traffic         │
│   • DNS (port 53) and HTTPS (port 443) egress allowed             │
│   • Prometheus scraping allowed from monitoring namespace         │
│                                                                   │
│ Layer 5: RBAC (Access Control)                                    │
│ ──────────────────────────────                                    │
│   • dev:        Full read/write (developers can experiment)       │
│   • staging:    Read + deploy (test production-like)              │
│   • production: Read-only (only GitOps/ArgoCD can deploy)         │
│                                                                   │
│ Layer 6: TLS (Transport)                                          │
│ ────────────────────────                                          │
│   cert-manager with self-signed CA (lab) / ACME/Vault (prod)      │
│                                                                   │
└───────────────────────────────────────────────────────────────────┘
```

---

## 6. Environment Promotion Model

```
┌───────────────────────────────────────────────────────────────────┐
│        Kustomize overlays control per-environment config           │
└──────────────┬───────────────────┬───────────────────┬────────────┘
               │                   │                   │
               ▼                   ▼                   ▼
    ┌──────────────────┐ ┌──────────────────┐ ┌──────────────────┐
    │       DEV        │ │     STAGING      │ │   PRODUCTION     │
    ├──────────────────┤ ├──────────────────┤ ├──────────────────┤
    │ Replicas: 1      │ │ Replicas: 2      │ │ Replicas: 3      │
    │ HPA: 1–2         │ │ HPA: 2–5         │ │ HPA: 3–10        │
    │ CPU: 100m req    │ │ CPU: 150m req    │ │ CPU: 200m req    │
    │ Mem: 128Mi       │ │ Mem: 192Mi       │ │ Mem: 256Mi       │
    │ :latest OK       │ │ No :latest       │ │ No :latest       │
    │ Full RBAC        │ │ Limited RBAC     │ │ Read-only RBAC   │
    │                  │ │                  │ │                  │
    │ Quota:           │ │ Quota:           │ │ Quota:           │
    │   8 CPU req      │ │   16 CPU req     │ │   32 CPU req     │
    │   16Gi mem req   │ │   32Gi mem req   │ │   64Gi mem req   │
    │   50 pods max    │ │   100 pods max   │ │   200 pods max   │
    └────────┬─────────┘ └────────┬─────────┘ └──────────────────┘
             │   CI auto          │   Manual
             └─── promote ───────►└─── approval ──►
```

---

## 7. Automation Layer (Ansible)

The Ansible playbook (`09-ansible/`) automates TeamCity's first-time setup — the parts that can't be done via `vagrant up` provisioning alone:

```
ansible-playbook setup-teamcity-project.yaml
          │
          ▼
   1. Initialize git repo at /opt/sample-app on TeamCity VM
          │
          ▼
   2. Wait for TeamCity server to be HTTP-ready
          │
          ▼
   3. Extract super-user token from Docker logs
          │
          ▼
   4. Accept license agreement
          │
          ▼
   5. Create admin user (admin / SuperAdmin@123)
          │
          ▼
   6. Authorize the build agent
          │
          ▼
   7. Create the "Claims Processor" project
          │
          ▼
   8. Create a VCS root pointing to /opt/sample-app
          │
          ▼
   9. Enable Versioned Settings (Kotlin DSL)
          │
          ▼
   TeamCity reads .teamcity/settings.kts from the repo
   and auto-creates the full CI/CD pipeline
```

---

## 8. Component Map — What Lives Where

```
Repository Structure                          Cluster / VM Target
────────────────────                          ────────────────────

01-argocd/                               →   argocd namespace (rke2-server)
   argocd-project-platform.yaml               Platform team deployment scope
   argocd-project-apps.yaml                    App team deployment scope

02-teamcity-config/                      →   teamcity VM (Docker containers)
   shared-library/                             Reusable pipeline definitions
     PythonMicroservicePipeline.kt             Python: build→test→scan→docker→deploy

03-gitops-repo/                          →   Source of truth for ArgoCD
   apps/claims-processor/                      Per-app Kustomize manifests
     base/                                     Shared deployment, service, HPA, etc.
     overlays/dev|staging|production/          Env-specific patches
   cluster-config/                             Cluster-wide configuration
     namespaces/                               dev, staging, prod + quotas
     rbac/                                     Developer roles & bindings
     network-policies/                         Default-deny per namespace

04-kyverno-policies/                     →   kyverno namespace (cluster-wide)
   4 ClusterPolicy YAMLs                       Admission control guardrails

05-monitoring/                           →   monitoring namespace
   prometheus/ + grafana/ + loki/              Observability stack config

06-cert-manager/                         →   cert-manager namespace
   self-signed-issuer.yaml                     TLS certificate automation

07-sample-app/                           →   dev namespace (Helm release)
   app.py + Dockerfile + helm-chart/           Reference Python Flask microservice

08-service-template/                     →   Developer's laptop (local CLI)
   create-service.sh                           Scaffold generator (golden path)

09-ansible/                              →   teamcity VM (SSH)
   playbooks/setup-teamcity-project.yaml       Automate TeamCity first-time config

scripts/                                 →   VMs (Vagrant provisioners)
   install-rke2-server.sh                      RKE2 + Rancher bootstrap
   install-rke2-agent.sh                       Worker node join
   install-teamcity.sh                         TeamCity Docker setup
   deploy-platform.sh                          Platform stack orchestrator
```

---

## 9. Access Points

| Service    | URL                           | Credentials            |
|------------|-------------------------------|------------------------|
| Rancher    | `https://192.168.56.10`       | admin / SuperAdmin@123 |
| ArgoCD     | `https://192.168.56.10:30443` | admin / SuperAdmin@123     |
| Grafana    | `http://192.168.56.10:30300`  | admin / SuperAdmin@123    |
| Prometheus | `http://192.168.56.10:30090`  | —                      |
| TeamCity   | `http://192.168.56.30:8111`   | admin / SuperAdmin@123 |
| Sample App | `http://192.168.56.10:30080`  | —                      |

---

## 10. End-to-End Data Flow Summary

```
Developer writes code
          │
          ▼
Push to Git repo
          │
          ▼
TeamCity detects VCS change (trigger)
          │
          ▼
Kotlin DSL pipeline executes:
   build → test → trivy scan → docker build → docker push
          │
          ▼
TeamCity updates image tag in GitOps repo overlay
          │
          ▼
ArgoCD detects drift (30s poll interval)
          │
          ▼
ArgoCD applies Kustomize manifests to cluster
          │
          ▼
Kyverno admission webhook validates the deployment
          │
          ▼
Kubernetes rolls out new pods
          │
          ▼
Prometheus scrapes /metrics via ServiceMonitor
          │
          ▼
Grafana displays RED dashboard, Loki shows logs
          │
          ▼
Service is live, observable, and policy-compliant
```

---

*This platform embodies the principle: "make the right thing the easy thing." Developers get a pre-built, secure, observable service with a single CLI command, and the platform ensures governance without slowing anyone down.*
