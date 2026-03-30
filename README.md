# Kubernetes Learning Lab

A hands-on lab working through Kubernetes from the ground up — local cluster with minikube, a real app, monitoring, autoscaling, CI/CD, and etcd backups.

**Learning path:** Cluster setup → App deployment → Autoscaling → Monitoring → etcd backups → *(next: Terraform + EKS)*

---

## Table of Contents

- [Architecture overview](#architecture-overview)
- [Quick start](#quick-start)
- [File-by-file explanation](#file-by-file-explanation)
  - [app/](#app)
  - [k8s/](#k8s)
  - [backup/](#backup)
  - [monitoring/](#monitoring)
  - [iam/](#iam)
  - [scripts/](#scripts)
  - [.github/workflows/](#githubworkflows)
- [CI/CD pipeline](#cicd-pipeline)
- [Key concepts explained](#key-concepts-explained)
- [Cost notes](#cost-notes)

---

## Architecture overview

```
┌──────────────────────────────────────────────────────────────┐
│  minikube (local)                                            │
│                                                              │
│  ┌─────────────┐   ┌─────────────┐   ┌──────────────────┐   │
│  │  control-   │   │   worker    │   │  monitoring ns   │   │
│  │  plane node │   │   node      │   │                  │   │
│  │             │   │             │   │  Prometheus       │   │
│  │  etcd ◄─────┼───┼── CronJob   │   │  Grafana          │   │
│  │  (backup    │   │  (every 30m)│   │  Alertmanager     │   │
│  │   → S3)     │   │             │   └──────────────────┘   │
│  └─────────────┘   │  ┌────────┐ │                          │
│                    │  │lab-app │ │   lab ns                 │
│                    │  │pod x2  │ │   ↑ HPA scales 2–6       │
│                    │  │(+HPA)  │ │   ↑ on CPU > 50%         │
│                    │  └────────┘ │                          │
│                    └─────────────┘                          │
└──────────────────────────────────────────────────────────────┘
           ↑ git push to main
┌─────────────────────┐
│  GitHub Actions      │
│  build → push GHCR  │
│  (optional deploy)  │
└─────────────────────┘
```

---

## Quick start

**Prerequisites:** Docker Desktop, minikube, kubectl, helm

```bash
# 1. Clone and enter the repo
git clone https://github.com/YOUR_USERNAME/lab
cd lab

# 2. Start the whole lab (builds images, applies all manifests)
./scripts/setup.sh

# 3. Access the app
kubectl port-forward svc/lab-app 8080:80 -n lab
# → http://localhost:8080
# → http://localhost:8080/health
# → http://localhost:8080/metrics

# 4. Tear everything down when done
./scripts/teardown.sh
```

---

## File-by-file explanation

### `app/`

The application you are deploying. It is intentionally simple so you can focus on the infrastructure around it.

---

#### `app/server.js`

A minimal Node.js/Express HTTP server with three endpoints:

| Endpoint | Purpose |
|---|---|
| `GET /` | Returns a JSON greeting. Includes `POD_NAME` and `NODE_NAME` from env vars — proves which pod and node handled the request. |
| `GET /health` | Returns `{"status":"ok"}`. Used by Kubernetes readiness and liveness probes to know if the app is alive. |
| `GET /metrics` | Returns plain-text Prometheus metrics. The single metric `http_requests_total` is a counter that increments on every request, in any order. |

**Why plain text for metrics?** Prometheus defines a simple text exposition format. Libraries exist to do this automatically (e.g. `prom-client`), but generating it by hand here makes the format transparent.

---

#### `app/package.json`

Standard Node.js project manifest. Only one dependency: `express`. The `start` script (`node server.js`) is what Kubernetes calls via `CMD ["npm", "start"]` in the Dockerfile.

---

#### `app/Dockerfile`

```
FROM node:20-alpine          ← small base image (~50 MB vs ~900 MB for full node)
WORKDIR /app
COPY package*.json ./        ← copy manifest first (Docker layer cache trick)
RUN npm install --production ← install only runtime deps, skip devDependencies
COPY . .                     ← copy source after installing — only changes here
                               bust the npm cache layer, not vice-versa
EXPOSE 3000
USER node                    ← drop to non-root user (uid 1000) for security
CMD ["npm", "start"]
```

**Layer caching:** `package.json` changes rarely; source code changes often. Copying them in separate steps means Docker reuses the cached `npm install` layer on every code-only change — much faster builds.

**Non-root user:** Running as `USER node` means a container escape doesn't give the attacker root on the host. This is a baseline container hardening practice.

---

### `k8s/`

All Kubernetes manifest files. `kubectl apply -f` reads these and reconciles cluster state to match.

---

#### `k8s/namespace.yaml`

```yaml
kind: Namespace
metadata:
  name: lab
```

A namespace is a virtual cluster inside the cluster. It gives you:
- **Isolation:** resources in `lab` don't collide with resources in `monitoring` or `kube-system`.
- **Access control:** RBAC policies can be scoped to a namespace.
- **Easy cleanup:** `kubectl delete namespace lab` removes everything inside it.

The label `app.kubernetes.io/managed-by: kubectl` is a convention — it documents that this resource is managed manually (vs. Helm, Argo CD, etc.).

---

#### `k8s/deployment.yaml`

The core workload resource. Key sections explained:

```yaml
replicas: 2              ← always keep 2 pods running
selector/matchLabels     ← how the Deployment finds "its" pods (must match template labels)
```

**Environment variables from the Downward API:**
```yaml
- name: POD_NAME
  valueFrom:
    fieldRef:
      fieldPath: metadata.name
```
The Downward API lets a pod read its own metadata without calling the API server. Here it injects the pod's name and node name as env vars so `server.js` can report them in responses — useful for proving which pod served a request.

**Resources:**
```yaml
resources:
  requests:              ← the scheduler uses this to find a node with enough capacity
    cpu: "100m"          ← 100 millicores = 0.1 CPU core
    memory: "64Mi"
  limits:                ← the container is killed if it exceeds these
    cpu: "250m"
    memory: "128Mi"
```
`requests` ≠ `limits` is intentional. Requests are the guaranteed floor; limits are the hard ceiling. The gap lets the pod burst when the node has idle capacity.

**Probes:**
```yaml
readinessProbe:          ← is the pod ready to receive traffic?
  httpGet: /health
  initialDelaySeconds: 5 ← wait 5s before first check (let app start)
  periodSeconds: 10      ← check every 10s

livenessProbe:           ← is the pod still alive? restart if not
  httpGet: /health
  initialDelaySeconds: 15
  periodSeconds: 20
```
- **Readiness failing** → pod is removed from the Service load balancer. Traffic stops going to it but it is not restarted.
- **Liveness failing** → Kubernetes kills and restarts the container.

Both probe `GET /health`. The key insight: a pod can be alive but not ready (e.g. still warming up a cache).

`imagePullPolicy: Never` tells Kubernetes not to contact any registry — use whatever is already in the node's local Docker daemon. This is required because we build with `eval $(minikube docker-env)` which builds directly into minikube's daemon, not the host's.

---

#### `k8s/service.yaml`

```yaml
kind: Service
type: NodePort
selector:
  app: lab-app          ← routes traffic to all pods with this label
ports:
  - port: 80            ← the port clients use to reach the Service
    targetPort: 3000    ← the port the container is actually listening on
```

A Service is a stable virtual IP + DNS name in front of a set of pods. Without it, you'd have to track individual pod IPs which change whenever pods restart.

**NodePort** exposes the Service on a port on every node (30000–32767 range). `kubectl port-forward` tunnels from your laptop into the cluster — it's the easiest way to reach a NodePort service from outside minikube.

---

#### `k8s/hpa.yaml`

HorizontalPodAutoscaler — automatically adjusts the number of pod replicas based on observed metrics.

```yaml
minReplicas: 2
maxReplicas: 6
metrics:
  - type: Resource
    resource:
      name: cpu
      target:
        type: Utilization
        averageUtilization: 50    ← scale out when avg CPU > 50% of requests
```

**How it works:** The HPA controller (runs in the control plane) checks metrics every 15 seconds. If average CPU across all pods exceeds 50% of their `requests.cpu`, it increases the replica count. If CPU drops, it scales back down (after a cool-down period to prevent thrashing).

**Requires:** metrics-server (`minikube addons enable metrics-server`).

---

#### `k8s/servicemonitor.yaml`

A CRD (Custom Resource Definition) introduced by Prometheus Operator (part of kube-prometheus-stack).

```yaml
kind: ServiceMonitor
spec:
  selector:
    matchLabels:
      app: lab-app      ← find Services with this label
  endpoints:
    - port: http
      path: /metrics
      interval: 15s     ← scrape every 15 seconds
```

Instead of writing static Prometheus scrape configs, the Operator watches for `ServiceMonitor` resources and dynamically adds scrape targets. The label `release: kube-prometheus-stack` is how Prometheus Operator decides which ServiceMonitors to trust — it must match the `serviceMonitorSelector` configured in the Helm chart.

---

#### `k8s/prometheusrule.yaml`

Another Prometheus Operator CRD — defines alerting rules.

**Rule 1: PodCrashLooping**
```yaml
expr: rate(kube_pod_container_status_restarts_total{namespace="lab"}[5m]) * 60 > 0
for: 5m
```
`rate()` computes per-second restart rate over 5 minutes. Multiplied by 60 = restarts per minute. If any pod restarts even once in 5 minutes and that condition holds for 5 minutes, the alert fires.

**Rule 2: HighCPU**
```yaml
expr: sum(rate(container_cpu_usage_seconds_total[2m])) / sum(kube_pod_container_resource_requests[...cpu]) > 0.8
for: 3m
```
Actual CPU usage divided by requested CPU. Fires when the ratio exceeds 80% for 3 minutes. Note the HPA would have already scaled out at 50% — this alert catches cases where scaling didn't help fast enough.

---

#### `k8s/etcd-backup-cronjob.yaml`

```yaml
kind: CronJob
schedule: "*/30 * * * *"      ← cron syntax: every 30 minutes
concurrencyPolicy: Forbid      ← if previous job still running, skip this run
```

**Why control-plane node?**
```yaml
nodeSelector:
  node-role.kubernetes.io/control-plane: ""
tolerations:
  - key: node-role.kubernetes.io/control-plane
    effect: NoSchedule
```
etcd's TLS certificates live at `/etc/kubernetes/pki/etcd/` on the control-plane host filesystem. The CronJob mounts this path via a `hostPath` volume. Regular pods can't be scheduled on the control-plane because it has a `NoSchedule` taint — the toleration overrides that for this specific pod.

**Volumes:**
```yaml
volumes:
  - name: etcd-certs
    hostPath:
      path: /etc/kubernetes/pki/etcd   ← mounts host directory into pod
  - name: tmp
    emptyDir: {}                        ← ephemeral scratch space (cleared on pod exit)
```

---

#### `k8s/secrets/etcd-backup-secret.example.yaml`

A template showing the shape of the Secret without real values. The pattern:
- `*.example.yaml` is committed — shows what fields are needed
- The real `etcd-backup-secret.yaml` goes in `.gitignore` — never committed

`stringData` lets you write plain-text values; Kubernetes base64-encodes them automatically when storing the Secret. When the pod reads from `envFrom.secretRef`, each key becomes an environment variable.

---

### `backup/`

#### `backup/Dockerfile`

Builds the image used by the etcd backup CronJob.

```
FROM alpine:3.19           ← minimal base (~8 MB)
ARG ETCD_VERSION=v3.5.12
RUN apk add ... awscli     ← installs AWS CLI via pip
RUN curl ... etcdctl       ← downloads just the etcdctl binary (not full etcd)
COPY etcd-backup.sh        ← the script that does the actual work
```

Two tools are needed: `etcdctl` to snapshot etcd, and `aws` CLI to upload to S3.

---

#### `backup/etcd-backup.sh`

The backup script runs in 5 numbered steps:

```
[1/5] etcdctl snapshot save   → writes a point-in-time snapshot of all etcd data
[2/5] etcdctl snapshot status → verifies the snapshot file is not corrupt
[3/5] gzip                    → compresses to reduce S3 storage size
[4/5] aws s3 cp               → uploads with STANDARD_IA storage class
[5/5] rotate                  → deletes backups older than 30 days from S3
```

**Why `set -euo pipefail`?** Exit immediately if any command fails (`-e`), treat unset variables as errors (`-u`), and propagate pipe failures (`-o pipefail`). Without this, the script would silently continue after a failed snapshot.

**STANDARD_IA (Infrequent Access):** ~40% cheaper than STANDARD S3. Chosen because backups are written often but rarely read (only during disaster recovery). There is a minimum 30-day charge per object and a retrieval fee — acceptable for backups.

**CloudWatch heartbeat:** After a successful backup, sends a metric value of `1`. You can create a CloudWatch alarm that fires when no metric arrives for >35 minutes — "alerting on silence" rather than on failure, which catches cases where the CronJob never ran at all.

---

### `monitoring/`

#### `monitoring/kube-prometheus-values.yaml`

Helm values overrides for the `kube-prometheus-stack` chart. The chart installs Prometheus, Grafana, and Alertmanager together.

Key overrides explained:

```yaml
prometheus:
  prometheusSpec:
    ruleNamespaceSelector: {}        ← {} means "all namespaces"
    serviceMonitorNamespaceSelector: {}
    serviceMonitorSelector: {}       ← pick up monitors from any namespace
```
By default, Prometheus Operator only watches resources in its own namespace. These empty selectors open it up to watch all namespaces — necessary so `ServiceMonitor` and `PrometheusRule` objects in the `lab` namespace are discovered.

```yaml
    retention: 7d          ← keep 7 days of metrics (reduces disk usage in local lab)
grafana:
  adminPassword: "admin"   ← change in production; fine for local learning
  service:
    type: NodePort         ← exposes Grafana on a node port for easy browser access
```

Resource limits are set conservatively so the lab runs on a laptop (2 nodes, 4 GB RAM total).

---

### `iam/`

AWS IAM configuration for the etcd backup service account. **Least privilege** — the policy grants only the exact permissions needed, nothing more.

#### `iam/etcd-backup-policy.json`

Four statements, each with a specific purpose:

| Sid | Action | Why |
|---|---|---|
| `AllowPutBackups` | `s3:PutObject` on `etcd-backups/*` | Upload new backup files |
| `AllowListBackups` | `s3:ListBucket` with prefix condition | List existing backups to find old ones |
| `AllowDeleteOldBackups` | `s3:DeleteObject` on `etcd-backups/*` | Rotate old backups |
| `AllowCloudWatchHeartbeat` | `cloudwatch:PutMetricData` with namespace condition | Send heartbeat metric |

The `Condition` on `AllowListBackups` restricts listing to the `etcd-backups/` prefix — even if someone gets these credentials, they can't list the rest of the bucket.

---

#### `iam/lifecycle.json`

An S3 bucket lifecycle rule — configured on the bucket itself (not via the app) so objects are automatically deleted by AWS even if the rotation script fails.

```json
"Expiration": { "Days": 30 }              ← delete objects 30 days after creation
"NoncurrentVersionExpiration": { "NoncurrentDays": 1 }  ← clean up old versions fast
```

This is a belt-and-suspenders approach: the script rotates, and S3 lifecycle is the safety net.

---

### `scripts/`

#### `scripts/setup.sh`

One-command lab standup. What it does in order:

1. `minikube start` — creates a 2-node cluster using Docker as the VM driver
2. `eval $(minikube docker-env)` — re-points the Docker CLI at minikube's internal daemon. Any `docker build` after this goes into minikube, not your host Docker. **This is why `imagePullPolicy: Never` works** — the image is already inside the cluster.
3. `docker build` both images
4. `kubectl apply` all manifests
5. `kubectl rollout status` — waits and confirms pods are running before returning

After setup, it prints instructions for installing monitoring (Helm) since that step is optional and slower.

---

#### `scripts/teardown.sh`

Deletes both namespaces (`lab` and `monitoring`) then destroys the minikube cluster entirely. `--ignore-not-found` prevents errors if the namespace was never created.

---

### `.github/workflows/`

#### `.github/workflows/deploy.yml`

GitHub Actions CI/CD pipeline. Triggers on every push to `main`.

**Job 1: `build-and-push`**

```yaml
permissions:
  packages: write      ← required to push to GitHub Container Registry (GHCR)
```

Steps:
1. **Checkout** — standard, clones the repo into the runner
2. **Log in to GHCR** — uses `GITHUB_TOKEN` which GitHub provides automatically. No secrets to configure.
3. **Extract metadata** — `docker/metadata-action` generates two tags:
   - `sha-a1b2c3d` — the short git SHA, unique per commit, used for traceability
   - `latest` — always points to the most recent build
4. **Build and push** — builds `./app`, pushes both tags to `ghcr.io/USERNAME/lab-app`

**Layer cache with GitHub Actions Cache:**
```yaml
cache-from: type=gha
cache-to: type=gha,mode=max
```
Docker layer cache is stored in GitHub's cache service. Subsequent builds reuse unchanged layers — significantly faster builds after the first run.

**Job 2: `deploy`**

```yaml
if: ${{ secrets.KUBECONFIG != '' }}     ← skipped entirely if secret not set
```

If you add a `KUBECONFIG` secret (base64-encoded kubeconfig pointing to a reachable cluster), this job will:
1. Decode it into `~/.kube/config`
2. Run `kubectl set image` to update the deployment to the new image tag
3. Wait for rollout to complete

For local minikube, this job is always skipped — minikube is not reachable from GitHub's runners. The CI (build + push) still runs and is useful.

---

## CI/CD pipeline

```
git push → GitHub Actions trigger
              │
              ▼
         build Docker image
              │
              ▼
         push to ghcr.io/USERNAME/lab-app
              │        └── tag: latest
              │        └── tag: sha-<short-git-sha>
              │
              ▼
         (if KUBECONFIG secret set)
         kubectl set image → rolling update → rollout status
```

**Rolling update** (the default Deployment strategy): Kubernetes brings up new pods before terminating old ones. Zero downtime — the Service always has healthy pods to route to.

---

## Key concepts explained

### Why 2 replicas minimum?

A single replica means any restart = downtime. With 2 replicas and a rolling update strategy, Kubernetes can take one pod down while the other serves traffic.

### What is a CRD?

Custom Resource Definition — extends the Kubernetes API with new resource types. `ServiceMonitor` and `PrometheusRule` are not built-in Kubernetes kinds; they are registered by Prometheus Operator when you install the Helm chart. After that, `kubectl apply -f servicemonitor.yaml` works just like applying a built-in resource.

### Why GHCR over Docker Hub?

GitHub Container Registry (GHCR) is free for public repos and integrated with GitHub Actions via `GITHUB_TOKEN`. Docker Hub has pull rate limits for anonymous and free users.

### Secrets management

This lab uses Kubernetes `Secret` objects (base64-encoded, stored in etcd). For production you would use an external secrets manager (AWS Secrets Manager, HashiCorp Vault) and a tool like External Secrets Operator to sync them into Kubernetes Secrets. The pattern here establishes the shape; the storage mechanism can be swapped later.

---

## Cost notes

Everything in this lab is **free**:

| Component | Cost |
|---|---|
| minikube | Free — runs locally |
| GitHub Actions | Free tier: 2,000 min/month for public repos |
| GHCR | Free for public repos |
| etcd backup to S3 | Requires AWS account; S3 free tier: 5 GB + 2,000 PUT requests/month. At one backup every 30 min = ~1,440 PUTs/month — within free tier if the bucket is new. |
| CloudWatch | Free tier: 10 custom metrics, 1M API requests/month |

To avoid all AWS costs: skip the etcd backup setup. The rest of the lab (cluster, app, CI/CD, monitoring) costs nothing.
