#!/usr/bin/env bash
# setup.sh — one-command lab standup
set -euo pipefail

NAMESPACE=lab
REGISTRY="localhost:5000"

echo "==> Starting minikube (2 nodes, 2 CPUs, 4 GB RAM)..."
minikube start --driver=docker --nodes=2 --cpus=2 --memory=4096

# Enable the in-cluster registry addon.
# This deploys a registry pod in kube-system and configures every node
# to allow insecure pulls from localhost:5000.
# We use this instead of 'minikube docker-env' because docker-env only
# works with single-node clusters.
echo "==> Enabling in-cluster registry..."
minikube addons enable registry

echo "==> Waiting for registry pod to be ready..."
kubectl rollout status deployment/registry -n kube-system --timeout=120s

# Forward the in-cluster registry to localhost:5000 so we can push from the host.
# The pod sees the same :5000 address because minikube configures that mapping
# on all nodes automatically when the registry addon is enabled.
echo "==> Forwarding registry to localhost:5000..."
kubectl port-forward --namespace kube-system service/registry 5000:80 &
REGISTRY_PID=$!
# Give the forward a moment to establish before we push
sleep 3

# Ensure we kill the port-forward when the script exits (success or error)
trap 'kill ${REGISTRY_PID} 2>/dev/null || true' EXIT

echo "==> Building and pushing app image..."
docker build -t "${REGISTRY}/lab-app:latest" ./app
docker push "${REGISTRY}/lab-app:latest"

echo "==> Building and pushing etcd-backup image..."
docker build -t "${REGISTRY}/etcd-backup:latest" ./backup
docker push "${REGISTRY}/etcd-backup:latest"

echo "==> Applying Kubernetes manifests..."
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/deployment.yaml
kubectl apply -f k8s/service.yaml
kubectl apply -f k8s/hpa.yaml

echo "==> Setting default namespace to ${NAMESPACE}..."
kubectl config set-context --current --namespace="${NAMESPACE}"

echo "==> Waiting for pods to be ready..."
kubectl rollout status deployment/lab-app -n "${NAMESPACE}" --timeout=120s

echo ""
echo "==> Lab is up!"
echo "    App:       kubectl port-forward svc/lab-app 8080:80 -n ${NAMESPACE}"
echo "    Dashboard: minikube dashboard"
echo ""
echo "==> To install monitoring:"
echo "    helm repo add prometheus-community https://prometheus-community.github.io/helm-charts"
echo "    helm repo update"
echo "    helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \\"
echo "      --namespace monitoring --create-namespace -f monitoring/kube-prometheus-values.yaml"
echo "    kubectl apply -f k8s/servicemonitor.yaml"
echo "    kubectl apply -f k8s/prometheusrule.yaml"
