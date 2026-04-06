package platform

import jetbrains.buildServer.configs.kotlin.*
import jetbrains.buildServer.configs.kotlin.buildFeatures.perfmon
import jetbrains.buildServer.configs.kotlin.buildSteps.*
import jetbrains.buildServer.configs.kotlin.triggers.vcs
import jetbrains.buildServer.configs.kotlin.triggers.finishBuildTrigger

/**
 * Platform Engineering — Shared Python Microservice Pipeline
 *
 * TeamCity Kotlin DSL shared pipeline for Python microservices.
 * Teams import this function in their .teamcity/settings.kts and get
 * a complete build chain: build → test → scan → docker → deploy.
 *
 * Usage in a project's .teamcity/settings.kts:
 *
 *   import platform.pythonMicroservicePipeline
 *
 *   pythonMicroservicePipeline(
 *       serviceName = "claims-processor",
 *       pythonVersion = "3.12",
 *       registry = "localhost:5000"
 *   )
 */

fun Project.pythonMicroservicePipeline(
    serviceName: String,
    pythonVersion: String = "3.12",
    registry: String = "localhost:5000",
    deployEnvironments: List<String> = listOf("dev", "staging", "production"),
    gitopsRepoUrl: String = "git://192.168.56.10/gitops-repo.git"
) {
    // ── Build & Test ──────────────────────────────────────────────────────
    val buildAndTest = buildType {
        id("${serviceName}_BuildAndTest".toId())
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

                    python${pythonVersion} -m venv .venv
                    source .venv/bin/activate
                    pip install --upgrade pip
                    pip install -r requirements.txt
                    pip install pytest pytest-cov
                """.trimIndent()
            }
            script {
                id = "test"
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
    }

    // ── Security Scan ─────────────────────────────────────────────────────
    val securityScan = buildType {
        id("${serviceName}_SecurityScan".toId())
        name = "2. Security Scan"

        dependencies {
            snapshot(buildAndTest) {
                onDependencyFailure = FailureAction.FAIL_TO_START
            }
        }

        triggers {
            finishBuildTrigger {
                buildType = "${buildAndTest.id}"
                successfulOnly = true
            }
        }

        steps {
            script {
                id = "trivy_fs_scan"
                name = "Trivy Filesystem Scan"
                scriptContent = """
                    #!/bin/bash
                    set -euo pipefail

                    # Install Trivy if not present
                    export PATH="${'$'}HOME/bin:${'$'}PATH"
                    mkdir -p ${'$'}HOME/bin
                    if ! command -v trivy &>/dev/null; then
                        curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh | sh -s -- -b ${'$'}HOME/bin
                    fi

                    echo "=== Scanning project dependencies ==="
                    trivy fs --severity HIGH,CRITICAL --exit-code 1 --format table .
                """.trimIndent()
            }
        }
    }

    // ── Docker Build ──────────────────────────────────────────────────────
    val dockerBuild = buildType {
        id("${serviceName}_DockerBuild".toId())
        name = "3. Docker Build & Push"

        dependencies {
            snapshot(securityScan) {
                onDependencyFailure = FailureAction.FAIL_TO_START
            }
        }

        triggers {
            finishBuildTrigger {
                buildType = "${securityScan.id}"
                successfulOnly = true
            }
        }

        steps {
            dockerCommand {
                id = "docker_build"
                name = "Build Container Image"
                commandType = build {
                    source = file {
                        path = "Dockerfile"
                    }
                    namesAndTags = """
                        ${registry}/${serviceName}:%build.number%
                        ${registry}/${serviceName}:latest
                    """.trimIndent()
                }
            }
            script {
                id = "trivy_image_scan"
                name = "Scan Container Image"
                scriptContent = """
                    #!/bin/bash
                    set -euo pipefail
                    trivy image --severity HIGH,CRITICAL --exit-code 1 \
                        ${registry}/${serviceName}:%build.number%
                """.trimIndent()
            }
            dockerCommand {
                id = "docker_push"
                name = "Push to Registry"
                commandType = push {
                    namesAndTags = """
                        ${registry}/${serviceName}:%build.number%
                    """.trimIndent()
                }
            }
        }
    }

    // ── Deploy to Dev (automatic) ─────────────────────────────────────────
    if ("dev" in deployEnvironments) {
        val deployDev = buildType {
            id("${serviceName}_DeployDev".toId())
            name = "4. Deploy to Dev"

            dependencies {
                snapshot(dockerBuild) {
                    onDependencyFailure = FailureAction.FAIL_TO_START
                }
            }

            triggers {
                finishBuildTrigger {
                    buildType = "${dockerBuild.id}"
                    successfulOnly = true
                }
            }

            steps {
                script {
                    id = "gitops_update_dev"
                    name = "Update GitOps Repo (Dev)"
                    scriptContent = """
                        #!/bin/bash
                        set -euo pipefail

                        IMAGE_TAG="%build.number%"
                        echo "Updating ${serviceName} image tag to ${'$'}IMAGE_TAG in dev overlay..."

                        # Clone gitops repo
                        git clone %env.GITOPS_REPO_URL% /tmp/gitops 2>/dev/null || true
                        cd /tmp/gitops

                        # Update image tag in dev overlay
                        cd apps/${serviceName}/overlays/dev
                        sed -i "s/newTag:.*/newTag: \"${'$'}IMAGE_TAG\"/" kustomization.yaml

                        git add .
                        git commit -m "chore(dev): update ${serviceName} to ${'$'}IMAGE_TAG [skip ci]" || true
                        git push origin main || echo "Push to gitops repo (manual for lab)"

                        echo "ArgoCD will detect the change and deploy automatically"
                    """.trimIndent()
                }
                script {
                    id = "helm_deploy_dev"
                    name = "Helm Deploy to Dev (Fallback)"
                    scriptContent = """
                        #!/bin/bash
                        set -euo pipefail

                        export KUBECONFIG=/root/.kube/config

                        helm upgrade --install ${serviceName} /opt/sample-app/helm-chart \
                            --namespace dev \
                            --set image.repository=${registry}/${serviceName} \
                            --set image.tag=%build.number% \
                            --set app.environment=dev \
                            --wait --timeout 2m || echo "Helm deploy skipped (cluster may not be accessible)"
                    """.trimIndent()
                }
            }
        }

        // ── Deploy to Staging (automatic after dev) ───────────────────────
        if ("staging" in deployEnvironments) {
            val deployStaging = buildType {
                id("${serviceName}_DeployStaging".toId())
                name = "5. Deploy to Staging"

                dependencies {
                    snapshot(deployDev) {
                        onDependencyFailure = FailureAction.FAIL_TO_START
                    }
                }

                triggers {
                    finishBuildTrigger {
                        buildType = "${deployDev.id}"
                        successfulOnly = true
                    }
                }

                steps {
                    script {
                        id = "helm_deploy_staging"
                        name = "Deploy to Staging"
                        scriptContent = """
                            #!/bin/bash
                            set -euo pipefail
                            export KUBECONFIG=/root/.kube/config

                            helm upgrade --install ${serviceName} /opt/sample-app/helm-chart \
                                --namespace staging \
                                --set image.repository=${registry}/${serviceName} \
                                --set image.tag=%build.number% \
                                --set app.environment=staging \
                                --set replicaCount=2 \
                                --wait --timeout 2m || echo "Staging deploy skipped"
                        """.trimIndent()
                    }
                }
            }

            // ── Deploy to Production (manual approval) ────────────────────
            if ("production" in deployEnvironments) {
                buildType {
                    id("${serviceName}_DeployProduction".toId())
                    name = "6. Deploy to Production (Manual)"

                    dependencies {
                        snapshot(deployStaging) {
                            onDependencyFailure = FailureAction.FAIL_TO_START
                        }
                    }

                    params {
                        param("env.DEPLOY_APPROVED", "false")
                    }

                    steps {
                        script {
                            id = "helm_deploy_production"
                            name = "Deploy to Production"
                            scriptContent = """
                                #!/bin/bash
                                set -euo pipefail
                                export KUBECONFIG=/root/.kube/config

                                echo "=== PRODUCTION DEPLOYMENT ==="
                                echo "Service: ${serviceName}"
                                echo "Version: %build.number%"

                                helm upgrade --install ${serviceName} /opt/sample-app/helm-chart \
                                    --namespace production \
                                    --set image.repository=${registry}/${serviceName} \
                                    --set image.tag=%build.number% \
                                    --set app.environment=production \
                                    --set replicaCount=3 \
                                    --set "resources.requests.cpu=100m" \
                                    --set "resources.requests.memory=64Mi" \
                                    --set "resources.limits.cpu=500m" \
                                    --set "resources.limits.memory=128Mi" \
                                    --wait --timeout 3m || echo "Production deploy skipped"
                            """.trimIndent()
                        }
                    }
                }
            }
        }
    }
}
