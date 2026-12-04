pipeline {
    agent any

    parameters {
        string(name: 'BRANCH', defaultValue: 'dev', description: 'Git branch or release tag to build')
        choice(
            name: 'ENVIRONMENT',
            choices: ['auto', 'dev', 'prod'],
            description: 'Target Environment'
        )
        booleanParam(name: 'CLEANUP_UNUSED_IMAGES', defaultValue: true, description: 'Delete replaced/unused Docker & K3s containerd images after rollout')
    }

    environment {
        NAMESPACE = "${params.ENVIRONMENT && params.ENVIRONMENT != 'auto' ? params.ENVIRONMENT : (params.BRANCH == 'main' || params.BRANCH.startsWith('v') ? 'prod' : 'dev')}"
        IMAGE_NAME = 'ims-trace-ui'
        BUILD_TAG = "shared-b${env.BUILD_NUMBER}"
    }

    stages {
        stage('Checkout SCM') {
            steps {
                echo "===> Checking out branch ${params.BRANCH} for Web Log Viewer & Cluster Cleanup Hub"
                git branch: "${params.BRANCH}", credentialsId: 'github-token', url: 'https://github.com/arbhutale/ims-ci-logs.git'
            }
        }

        stage('Docker Build & Optimize') {
            steps {
                echo "===> Building Log Viewer & Tracer ${IMAGE_NAME}:${BUILD_TAG}..."
                sh """
                    docker build --build-arg BUILD_ID=${env.BUILD_NUMBER} -t ${IMAGE_NAME}:${BUILD_TAG} -t ${IMAGE_NAME}:latest .
                """
            }
        }

        stage('Container Runtime Import') {
            steps {
                echo "===> Importing Image into K3s Containerd..."
                sh """
                    docker save ${IMAGE_NAME}:${BUILD_TAG} ${IMAGE_NAME}:latest | ctr -n k8s.io images import -
                """
            }
        }

        stage('Kubernetes Rolling Deployment') {
            steps {
                echo "===> Rolling out web-log-viewer across shared & dev namespaces..."
                sh """
                    kubectl apply -f k8s/tracer-ui.yaml
                    for lns in shared dev; do
                        if kubectl get deployment web-log-viewer -n "\${lns}" >/dev/null 2>&1; then
                            kubectl set image deployment/web-log-viewer *=ims-trace-ui:${BUILD_TAG} -n "\${lns}"
                            kubectl rollout status deployment/web-log-viewer -n "\${lns}" --timeout=180s
                        fi
                    done
                """
            }
        }

        stage('Health Check & Smoke Test') {
            steps {
                sh """
                    echo "=== Log Viewer Health Check ==="
                    LOG_HOST="${env.NAMESPACE == 'prod' ? 'https://logs.smartseth.com' : 'https://logs.smartseth.dev'}"
                    curl -s -k -o /dev/null -w "Tracer UI HTTP Status: %{http_code}\\n" "\${LOG_HOST}/" || true
                    kubectl get pods -n shared -l app=web-log-viewer
                    kubectl get pods -n dev -l app=web-log-viewer
                """
            }
        }

        stage('Cleanup Old Images') {
            when { expression { params.CLEANUP_UNUSED_IMAGES } }
            steps {
                sh """
                    [ -x /var/jenkins_home/bin/cleanup-unused-images.sh ] && /var/jenkins_home/bin/cleanup-unused-images.sh --quiet || docker image prune -f
                """
            }
        }
    }

    post {
        success {
            echo "🎉 CI Logs & Tracer UI Pipeline Completed Successfully (${env.BUILD_TAG})!"
        }
        failure {
            echo "❌ CI Logs Pipeline Failed."
        }
    }
}
