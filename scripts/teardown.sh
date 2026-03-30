#!/usr/bin/env bash
# teardown.sh — destroy the local lab completely
set -euo pipefail

echo "==> Deleting Kubernetes resources..."
kubectl delete namespace lab --ignore-not-found
kubectl delete namespace monitoring --ignore-not-found

echo "==> Stopping and deleting minikube cluster..."
minikube delete

echo "==> Lab torn down."
