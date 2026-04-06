import jetbrains.buildServer.configs.kotlin.*
import jetbrains.buildServer.configs.kotlin.buildSteps.*
import jetbrains.buildServer.configs.kotlin.triggers.vcs
import jetbrains.buildServer.configs.kotlin.triggers.finishBuildTrigger
import jetbrains.buildServer.configs.kotlin.buildFeatures.perfmon

/*
 * =============================================================================
 * claims-processor — TeamCity Kotlin DSL Configuration
 * =============================================================================
 * This is the project's pipeline-as-code definition.
 *
 * In a production setup, this would import the shared library:
 *   import platform.pythonMicroservicePipeline
 *   project { pythonMicroservicePipeline(serviceName = "claims-processor") }
 *
 * For this lab, the full pipeline is defined inline so it works
 * standalone without publishing the shared library.
 * =============================================================================
 */

version = "2024.12"

project {
    description = "Insurance Claims Processor — Platform Engineering Lab"

    params {
        param("env.SERVICE_NAME", "claims-processor")
        param("env.PYTHON_VERSION", "3.12")
        param("env.REGISTRY", "claims-processor")  // local for lab
        param("env.GITOPS_REPO_URL", "git://192.168.56.10/gitops-repo.git")
    }

    // ── 1. Build & Test ───────────────────────────────────────────────────
    buildType(BuildAndTest)

    // ── 2. Security Scan ──────────────────────────────────────────────────
    buildType(SecurityScan)

    // ── 3. Docker Build ───────────────────────────────────────────────────
    buildType(DockerBuild)

    // ── 4. Deploy Dev ─────────────────────────────────────────────────────
    buildType(DeployDev)

    // ── 5. Deploy Staging ─────────────────────────────────────────────────
    buildType(DeployStaging)

    // ── 6. Deploy Production (manual) ─────────────────────────────────────
    buildType(DeployProduction)

    // ── 7. Delete Environment (manual) ────────────────────────────────────
    buildType(DeleteEnvironment)

    // Build chain: linear dependency
    // Build → Scan → Docker → Dev → Staging → Production
}

object BuildAndTest : BuildType({
    id("ClaimsProcessor_BuildAndTest")
    name = "1. Build & Test"

    vcs {
        root(DslContext.settingsRoot)
    }

    steps {
        script {
            id = "install_deps"
            name = "Install Dependencies"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                python3 -m venv .venv
                source .venv/bin/activate
                pip install --upgrade pip
                pip install -r requirements.txt
                pip install pytest pytest-cov
            """.trimIndent()
        }
        script {
            id = "run_tests"
            name = "Run Tests"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                source .venv/bin/activate
                pytest tests/ \
                    --junitxml=test-reports/results.xml \
                    --cov=app \
                    --cov-report=html:coverage-html \
                    --cov-report=term \
                    -v || true
            """.trimIndent()
        }
    }

    triggers {
        vcs {
            branchFilter = "+:*"
        }
    }

    features {
        perfmon {}
        feature {
            type = "xml-report-plugin"
            param("xmlReportParsing.reportType", "junit")
            param("xmlReportParsing.reportDirs", "test-reports/*.xml")
        }
    }

    artifactRules = """
        test-reports => test-reports
        coverage-html => coverage-html
    """.trimIndent()
})

object SecurityScan : BuildType({
    id("ClaimsProcessor_SecurityScan")
    name = "2. Security Scan"

    vcs {
        root(DslContext.settingsRoot)
    }

    dependencies {
        snapshot(BuildAndTest) {
            onDependencyFailure = FailureAction.FAIL_TO_START
        }
    }

    triggers {
        finishBuildTrigger {
            buildType = "${BuildAndTest.id}"
            successfulOnly = true
        }
    }

    steps {
        script {
            id = "trivy_scan"
            name = "Trivy Dependency Scan"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                export PATH="${'$'}HOME/bin:${'$'}PATH"
                mkdir -p ${'$'}HOME/bin
                if ! command -v trivy &>/dev/null; then
                    curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh | sh -s -- -b ${'$'}HOME/bin
                fi
                trivy fs --severity HIGH,CRITICAL --exit-code 1 --format table .
            """.trimIndent()
        }
    }
})

object DockerBuild : BuildType({
    id("ClaimsProcessor_DockerBuild")
    name = "3. Docker Build & Push"

    vcs {
        root(DslContext.settingsRoot)
    }

    dependencies {
        snapshot(SecurityScan) {
            onDependencyFailure = FailureAction.FAIL_TO_START
        }
    }

    triggers {
        finishBuildTrigger {
            buildType = "${SecurityScan.id}"
            successfulOnly = true
        }
    }

    steps {
        script {
            id = "docker_build"
            name = "Build Container Image"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                docker build -t %env.SERVICE_NAME%:%build.number% \
                             -t %env.SERVICE_NAME%:latest .
                echo "Image built: %env.SERVICE_NAME%:%build.number%"
            """.trimIndent()
        }
        script {
            id = "trivy_image"
            name = "Scan Container Image"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                trivy image --severity HIGH,CRITICAL --exit-code 0 \
                    %env.SERVICE_NAME%:%build.number% || true
            """.trimIndent()
        }
        script {
            id = "export_image"
            name = "Export Image for RKE2"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                docker save %env.SERVICE_NAME%:%build.number% \
                    -o /opt/sample-app/%env.SERVICE_NAME%.tar
                echo "%build.number%" > /opt/sample-app/image-tag.txt
                echo "Image exported to /opt/sample-app/%env.SERVICE_NAME%.tar (tag: %build.number%)"
            """.trimIndent()
        }
    }
})

object DeployDev : BuildType({
    id("ClaimsProcessor_DeployDev")
    name = "4. Deploy to Dev"

    dependencies {
        snapshot(DockerBuild) {
            onDependencyFailure = FailureAction.FAIL_TO_START
        }
    }

    triggers {
        finishBuildTrigger {
            buildType = "${DockerBuild.id}"
            successfulOnly = true
        }
    }

    steps {
        script {
            id = "deploy_dev"
            name = "Deploy to Dev via GitOps"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                export KUBECONFIG=/home/buildagent/.kube/config

                # Import image into RKE2 containerd on all nodes
                for NODE in 192.168.56.10 192.168.56.11; do
                    scp -o StrictHostKeyChecking=no /opt/sample-app/%env.SERVICE_NAME%.tar root@${'$'}NODE:/tmp/
                    ssh -o StrictHostKeyChecking=no root@${'$'}NODE "/var/lib/rancher/rke2/bin/ctr --address /run/k3s/containerd/containerd.sock -n k8s.io images import /tmp/%env.SERVICE_NAME%.tar && rm /tmp/%env.SERVICE_NAME%.tar"
                done

                IMAGE_TAG=${'$'}(cat /opt/sample-app/image-tag.txt)

                # Update GitOps repo — ArgoCD auto-syncs dev
                rm -rf /tmp/gitops-deploy
                git clone %env.GITOPS_REPO_URL% /tmp/gitops-deploy
                cd /tmp/gitops-deploy
                git config user.email "teamcity@lab.local"
                git config user.name "TeamCity CI"
                sed -i "s/newTag:.*/newTag: \"${'$'}IMAGE_TAG\"/" apps/%env.SERVICE_NAME%/overlays/dev/kustomization.yaml
                git add -A
                if git diff --cached --quiet; then
                    echo "Image tag already set to ${'$'}IMAGE_TAG — nothing to push"
                else
                    git commit -m "chore(dev): update %env.SERVICE_NAME% to ${'$'}IMAGE_TAG [skip ci]"
                    git push origin master
                fi

                echo "GitOps repo updated — ArgoCD will deploy %env.SERVICE_NAME%:${'$'}IMAGE_TAG to dev"
                rm -rf /tmp/gitops-deploy
            """.trimIndent()
        }
        script {
            id = "smoke_test_dev"
            name = "Smoke Test Dev"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail
                export KUBECONFIG=/home/buildagent/.kube/config

                echo "Waiting for deployment rollout in dev namespace..."
                for i in $(seq 1 30); do
                    if kubectl get deploy claims-processor -n dev &>/dev/null; then
                        echo "  Deployment found, waiting for rollout..."
                        kubectl rollout status deploy/claims-processor -n dev --timeout=120s && break
                    fi
                    echo "  Waiting for ArgoCD sync... (attempt ${'$'}i/30)"
                    sleep 10
                done

                # Wait for at least one pod to be Running
                kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=claims-processor -n dev --timeout=120s

                # Use kubectl port-forward (bypasses NetworkPolicy)
                kubectl port-forward svc/claims-processor -n dev 18080:80 &
                PF_PID=${'$'}!
                sleep 3

                # Health check
                curl -sf http://localhost:18080/healthz | jq .

                # Create a test claim
                curl -sf -X POST http://localhost:18080/api/v1/claims \
                    -H 'Content-Type: application/json' \
                    -d '{"title":"Smoke test claim","content":"Automated test"}' | jq .

                kill ${'$'}PF_PID 2>/dev/null || true
                echo "Smoke tests passed"
            """.trimIndent()
        }
    }
})

object DeployStaging : BuildType({
    id("ClaimsProcessor_DeployStaging")
    name = "5. Deploy to Staging"

    dependencies {
        snapshot(DeployDev) {
            onDependencyFailure = FailureAction.FAIL_TO_START
        }
    }

    triggers {
        finishBuildTrigger {
            buildType = "${DeployDev.id}"
            successfulOnly = true
        }
    }

    steps {
        script {
            id = "deploy_staging"
            name = "Deploy to Staging via GitOps"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail

                IMAGE_TAG=${'$'}(cat /opt/sample-app/image-tag.txt)

                # Update GitOps repo — ArgoCD auto-syncs staging
                rm -rf /tmp/gitops-deploy
                git clone %env.GITOPS_REPO_URL% /tmp/gitops-deploy
                cd /tmp/gitops-deploy
                git config user.email "teamcity@lab.local"
                git config user.name "TeamCity CI"
                sed -i "s/newTag:.*/newTag: \"${'$'}IMAGE_TAG\"/" apps/%env.SERVICE_NAME%/overlays/staging/kustomization.yaml
                git add -A
                if git diff --cached --quiet; then
                    echo "Image tag already set to ${'$'}IMAGE_TAG — nothing to push"
                else
                    git commit -m "chore(staging): update %env.SERVICE_NAME% to ${'$'}IMAGE_TAG [skip ci]"
                    git push origin master
                fi

                echo "GitOps repo updated — ArgoCD will deploy %env.SERVICE_NAME%:${'$'}IMAGE_TAG to staging"
                rm -rf /tmp/gitops-deploy
            """.trimIndent()
        }
    }
})

object DeployProduction : BuildType({
    id("ClaimsProcessor_DeployProduction")
    name = "6. Deploy to Production (MANUAL)"

    // This build must be triggered manually — production gate
    // In TeamCity UI: click "Run" on this build configuration

    dependencies {
        snapshot(DeployStaging) {
            onDependencyFailure = FailureAction.FAIL_TO_START
        }
    }

    steps {
        script {
            id = "deploy_production"
            name = "Deploy to Production via GitOps"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail

                echo "=== PRODUCTION DEPLOYMENT ==="
                echo "Service:  %env.SERVICE_NAME%"
                echo "Version:  %build.number%"
                echo "Time:     $(date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ)"

                IMAGE_TAG=${'$'}(cat /opt/sample-app/image-tag.txt)

                # Update GitOps repo — production requires manual ArgoCD sync
                rm -rf /tmp/gitops-deploy
                git clone %env.GITOPS_REPO_URL% /tmp/gitops-deploy
                cd /tmp/gitops-deploy
                git config user.email "teamcity@lab.local"
                git config user.name "TeamCity CI"
                sed -i "s/newTag:.*/newTag: \"${'$'}IMAGE_TAG\"/" apps/%env.SERVICE_NAME%/overlays/production/kustomization.yaml
                git add -A
                if git diff --cached --quiet; then
                    echo "Image tag already set to ${'$'}IMAGE_TAG — nothing to push"
                else
                    git commit -m "chore(production): update %env.SERVICE_NAME% to ${'$'}IMAGE_TAG [skip ci]"
                    git push origin master
                fi

                echo "GitOps repo updated with %env.SERVICE_NAME%:${'$'}IMAGE_TAG"
                echo "Production ArgoCD app requires MANUAL sync — go to ArgoCD UI and sync claims-processor-production"
                rm -rf /tmp/gitops-deploy
            """.trimIndent()
        }
    }
})

object DeleteEnvironment : BuildType({
    id("ClaimsProcessor_DeleteEnvironment")
    name = "7. Delete Environment (MANUAL)"

    params {
        select("env.TARGET_ENV", "dev",
            label = "Target Environment",
            description = "Select which environment to delete",
            display = ParameterDisplay.PROMPT,
            options = listOf("dev", "staging", "production"))
    }

    steps {
        script {
            id = "delete_environment"
            name = "Delete Environment"
            scriptContent = """
                #!/bin/bash
                set -euo pipefail

                ENV="${'$'}{TARGET_ENV}"
                SERVICE="%env.SERVICE_NAME%"
                APP_NAME="${'$'}SERVICE-${'$'}ENV"

                echo "=== DELETING ENVIRONMENT ==="
                echo "Environment: ${'$'}ENV"
                echo "ArgoCD App:  ${'$'}APP_NAME"

                # Delete ArgoCD Application (cascading delete removes all managed resources)
                if kubectl get application "${'$'}APP_NAME" -n argocd &>/dev/null; then
                    kubectl delete application "${'$'}APP_NAME" -n argocd
                    echo "ArgoCD application '${'$'}APP_NAME' deleted"
                else
                    echo "ArgoCD application '${'$'}APP_NAME' not found — skipping"
                fi

                # Delete namespace
                if kubectl get namespace "${'$'}ENV" &>/dev/null; then
                    kubectl delete namespace "${'$'}ENV"
                    echo "Namespace '${'$'}ENV' deleted"
                else
                    echo "Namespace '${'$'}ENV' not found — skipping"
                fi

                echo "=== DONE ==="
            """.trimIndent()
        }
    }
})
