#!/usr/bin/env bash
# setup.sh — one-command lab standup
set -euo pipefail

NAMESPACE=lab

echo "==> Starting minikube (1 node, 2 CPUs, 4 GB RAM)..."
minikube start --driver=docker --cpus=2 --memory=4096

# Single-node minikube: point the host Docker CLI at minikube's internal daemon.
# This means 'docker build' writes directly into the node — no registry needed.
# imagePullPolicy: Never in manifests tells Kubernetes to skip any registry lookup.
# NOTE: this only works for single-node. Multi-node requires a proper registry
# (we'll do that in Phase 5 with EKS + ECR).
echo "==> Pointing Docker CLI at minikube's daemon..."
eval "$(minikube docker-env)"

echo "==> Enabling metrics-server (required for HPA)..."
minikube addons enable metrics-server

echo "==> Building app image..."
docker build -t lab-app:latest ./app

echo "==> Building etcd-backup image..."
docker build -t etcd-backup:latest ./backup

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
