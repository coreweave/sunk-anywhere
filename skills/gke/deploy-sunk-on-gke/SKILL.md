---
name: deploy-sunk-on-gke
description: >
  Deploy SUNK (Slurm on Kubernetes) on Google Kubernetes Engine from scratch.
  Covers GKE cluster creation, NFS shared filesystem, MOCO MySQL, SUNK operator,
  Slurm chart with all GKE-specific adaptations, lock taint handling, and system
  pod patching. Use when asked to "deploy SUNK on GKE", "set up Slurm on GKE",
  "create a SUNK cluster on Google Cloud", or "install SUNK on a GKE cluster".
---

# Deploy SUNK on GKE

Deploy SUNK (Slurm on Kubernetes) on Google Kubernetes Engine. This skill covers the full initial deployment from a bare GCP project to a working Slurm cluster. Node pool names, machine types, and resource sizes are examples; adjust them for the target environment.

## Optional features — confirm each with the user before any cluster work

**Instruction to the agent (any harness — Claude Code, Codex, Cursor, plain
chat agent):** Read this list to the user and capture a yes/no per item
**before** running any deployment commands. Ask in chat if your harness has
no structured-input tool. Defaults are the recommended demo posture — the
user opts out explicitly.

1. **GPU compute** — opt-in node pool via `skills/gke/add-gpu-nodes-to-gke` (run after Step 11). Default: OFF.
2. **Cloud Monitoring dashboards** — "SUNK: Cluster Overview" + "SUNK: Job Metrics" in GCP console. Default: ON. Opt out: "skip monitoring".
3. **DCGM exporter + Slurm syncer scrape** — GPU + Slurm metrics into Cloud Monitoring (drives the dashboards above). Default: ON. Opt out: "skip gpu monitoring".
4. **Default local user + SSH key** — caller's SSH key, slurmdbd association so `sbatch` works immediately. Default: ON. Opt out: "skip user provisioning".
5. **Shared `/home` backend** — in-cluster NFS pod (default, single-AZ, demo). For production, swap to Filestore manually.
6. **Layer-on later (opt-in only)** - directory users via `configure-sunk-user-auth` (nsscache with LDAP or SCIM); SkyPilot via `connect-skypilot-to-sunk`.

## Scope: what this skill deploys (opt-out contract)

When the user says "deploy SUNK on GKE", run **every numbered step in this
skill** unless the user explicitly opts out of one. Do not stop after Step 7
just because compute nodes are healthy — the README's "What Gets Deployed"
list (dashboards, DCGM exporter + scrapes, default user) is part of the
contract and only ships if the corresponding step runs.

| Step       | Deliverable                                  | Skip flag from user (verbatim)   | Default |
|------------|----------------------------------------------|----------------------------------|---------|
| 1          | GKE Standard cluster                         | n/a (required)                   | always  |
| 2          | Namespaces, cert-manager, MOCO               | n/a (required)                   | always  |
| 3          | NFS server                                   | n/a (required)                   | always  |
| 4          | seccomp installer DaemonSet                  | n/a (required)                   | always  |
| 5          | SUNK operator                                | n/a (required)                   | always  |
| 6          | Slurm chart (CPU-only)                       | n/a (required)                   | always  |
| 7          | GKE system tolerations patch                 | n/a (required)                   | always  |
| 8          | Cloud Monitoring dashboards                  | "skip monitoring"                | yes     |
| 9          | DCGM exporter + Slurm syncer scrape config   | "skip gpu monitoring"            | yes     |
| 10         | Default local user with caller's SSH key     | "skip user provisioning"         | yes     |
| 11         | Verification loop (incl. dashboards/SSH)     | n/a (required)                   | always  |

If the user gives a narrower acceptance test (e.g. "don't stop until tests
pass"), treat that as the floor, not the ceiling. Steps 8–10 still run by
default. Confirm explicitly with the user before skipping any default step.

GPU node pools are **not** part of this skill — adding a GPU pool is an
opt-in via `skills/gke/add-gpu-nodes-to-gke`. If the user asks for GPUs as
part of the same deploy request, run that skill after Step 11.

## Step 0: GCP Prerequisites

Run these checks before anything else. Deploying on the wrong project or without quota wastes cluster creation time (~5 min) that you cannot recover.

```bash
# 1. Verify which GCP account is active (use corporate, not personal)
gcloud auth list

# 2. Set the target project explicitly
gcloud config set project YOUR_PROJECT_ID

# 3. Enable required APIs (idempotent, safe to re-run)
gcloud services enable container.googleapis.com compute.googleapis.com

# 4. Check CPU and GPU quota in the target region
export REGION="us-central1"  # Change to your target region
gcloud compute regions describe $REGION \
  --format="table(quotas.metric,quotas.limit,quotas.usage)" \
  --filter="quotas.metric:CPUS OR quotas.metric:GPU"
```

Verify that:
- The active account has Owner or Editor on the target project
- `container.googleapis.com` and `compute.googleapis.com` are enabled
- CPU quota has room for your node count (e.g., 8 CPUs for 2x e2-standard-4)
- If deploying GPU nodes later, **both** quotas have headroom for the GPU
  count you plan to add — global and regional are enforced separately:

  ```bash
  # Global accelerator quota
  gcloud compute project-info describe --project "$PROJECT_ID" \
    --format="table(quotas.metric,quotas.limit,quotas.usage)" \
    | grep GPUS_ALL_REGIONS

  # Regional accelerator quota (substitute the right metric for your GPU)
  gcloud compute regions describe "$REGION" --project "$PROJECT_ID" \
    --format="table(quotas.metric,quotas.limit,quotas.usage)" \
    | grep -E 'NVIDIA_(L4|A100|H100)_GPUS'
  ```

  Skipping the regional check is the most common reason a `node-pools create`
  succeeds but the underlying managed instance group spins on
  `Quota '... GPUS' exceeded`.

## Prerequisites

Before starting, verify the following tools are installed:

1. **gcloud CLI** with the GKE auth plugin:
   ```bash
   gcloud components install gke-gcloud-auth-plugin
   ```
2. **Helm 3** logged in to the SUNK chart registry. The SUNK and Slurm charts
   and the SUNK operator image are licensed and served from `sunk.cwcr.io`.
   Log in with a CoreWeave API access token: the token is the password and the
   token's email is the username (see
   https://docs.coreweave.com/products/sunk/sunk_anywhere/get-started). After
   logging in, fetch each chart's metadata as a preflight before installing so
   you don't discover network/auth issues mid-deploy:
   ```bash
   echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io \
     --username [EMAIL] --password-stdin

   # Preflight: confirm the charts are reachable before installing.
   helm show chart oci://sunk.cwcr.io/charts/sunk --version 8.3.0
   helm show chart oci://sunk.cwcr.io/charts/slurm --version 8.3.0
   ```
   The chart version is the SUNK version: both charts are published at `8.3.0`.
3. **kubectl** installed.
4. **cert-manager Helm repo** (needed for MOCO):
   ```bash
   helm repo add jetstack https://charts.jetstack.io
   ```
5. **MOCO Helm repo**:
   ```bash
   helm repo add moco https://cybozu-go.github.io/moco/
   ```

## Step 1: Create GKE Cluster

GKE Standard is required. Autopilot does not work (SUNK needs privileged pods, hostNetwork, custom DaemonSets, and fine-grained node pool control).

Use the shipped wrapper:

```bash
bash infrastructure/gke/create-cluster.sh --project YOUR_PROJECT_ID --yes
```

The script enables required APIs (container, compute, iamcredentials,
monitoring), creates the cluster with the budget-profile sizing (2x
`e2-standard-4`, `cloud.google.com/gke-nodepool=cpu-4` label,
Workload Identity enabled via `--workload-pool`), fetches credentials
into the active kubeconfig, and verifies nodes are Ready. Takes ~5-8
minutes. Cost: ~$6.40/day idle.

Flags you'll reach for:

```bash
--name           default: sunk
--zone           default: us-central1-a
--machine        default: e2-standard-4
--nodes          default: 2 (minimum 1; GKE rejects 0)
--pool           default: cpu-4 (the node label every Helm value expects)
--kubeconfig     write credentials to a specific file instead of the default
--dry-run        print the gcloud command; create nothing
```

**Minimum sizing:** 2x e2-standard-4 provides ~7.8 allocatable CPU and ~26 GiB RAM. The default GKE values request ~3.9 CPU in total (see "Minimum Resource Requirements"). `--num-nodes=0` is invalid for GKE; the script enforces `--nodes >= 1`.

## Step 2: Create Namespaces and Install Dependencies

### Namespaces

```bash
kubectl create namespace sunk
kubectl create namespace tenant-slurm
kubectl create namespace moco-system
kubectl create namespace cert-manager
kubectl create namespace monitoring
```

### Registry pull secret

The SUNK operator image (used by the operator, the syncer and the scheduler)
is pulled from `sunk.cwcr.io`. Create the `sunk-registry` pull secret in each
namespace a chart is installed into, using the same credentials as
`helm registry login`:

```bash
for ns in sunk tenant-slurm; do
  kubectl create secret docker-registry sunk-registry --namespace "$ns" \
    --docker-server=sunk.cwcr.io \
    --docker-username=[EMAIL] \
    --docker-password=[API-ACCESS-TOKEN]
done
```

### cert-manager (required by MOCO)

```bash
helm install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --set crds.enabled=true

# Wait for cert-manager CRDs + webhook before installing MOCO. MOCO's
# chart templates Issuer objects that require cert-manager to be
# fully up, otherwise MOCO install fails with
# `no matches for kind Issuer in version cert-manager.io/v1`.
kubectl -n cert-manager wait --for=condition=Available deploy \
  -l app.kubernetes.io/instance=cert-manager --timeout=2m
```

### MOCO MySQL operator

```bash
helm install moco moco/moco --namespace moco-system
```

MOCO is installed separately from the SUNK chart to avoid version and configuration conflicts. The SUNK chart's built-in MOCO installation is disabled (`moco.enabled: false` in `helm-values/base/sunk-values.yaml`).

## Step 3: Deploy NFS Server

GCE Persistent Disks are ReadWriteOnce only. SUNK requires shared `/home` across all pods (login and compute). An in-cluster NFS server backed by a PD solves this.

### NFS image compatibility (CRITICAL)

Only `itsthenetwork/nfs-server-alpine:12` works on GKE COS (Container-Optimized OS) nodes:

| Image | Works on GKE? | Failure reason |
|-------|---------------|----------------|
| `itsthenetwork/nfs-server-alpine:12` | Yes | Userspace NFS, no kernel module needed |
| `registry.k8s.io/volume-nfs:0.8` | No | Docker manifest v1 rejected by containerd v2.1 |
| `erichough/nfs-server:2.2.1` | No | Requires kernel NFS module not loaded on COS |

### NFS server manifest

The manifest ships as `infrastructure/gke/nfs-server.yaml` — no
customization required. It pins `storageClassName: premium-rwo`, the
lock-taint toleration, and `cloud.google.com/gke-nodepool=cpu-4`
affinity (matches the default pool created by `create-cluster.sh`).
Without the toleration the NFS server gets evicted as soon as SUNK
taints a node; without the affinity it can land on a GPU node.

Deploy:
```bash
kubectl apply -f infrastructure/gke/nfs-server.yaml
```

Wait for the NFS pod to reach Running before proceeding:
```bash
kubectl wait --for=condition=available deployment/nfs-server -n tenant-slurm --timeout=120s
```

## Step 4: Understand the Lock Taint (CRITICAL)

This is the single most important GKE-specific issue in the entire deployment. Read this before touching Helm values.

### What happens

The SUNK operator hardcodes a non-configurable `NoExecute` taint on every Kubernetes node running compute (NodeSet) pods:

```
sunk.coreweave.com/lock=true:NoExecute
```

On CoreWeave infrastructure, compute nodes are dedicated, so this is harmless. **On GKE with shared node pools, this taint evicts every pod that does not tolerate it**, including critical GKE system components:

- **konnectivity-agent**: Breaks `kubectl exec`, `kubectl logs`, and all webhook calls. This is the most disruptive failure because it makes the cluster nearly unmanageable.
- **kube-dns**: Breaks all in-cluster DNS resolution.
- **cert-manager**: Breaks certificate issuance, which breaks MOCO.
- **moco-controller**: Breaks MySQL management.
- **metrics-server**, **gmp-operator**, **event-exporter-gke**, **l7-default-backend**: Various cluster functionality degradation.

### Solution (two parts)

**Part 1:** Every SUNK and Slurm pod must tolerate the taint. The toleration
is:
```yaml
tolerations:
  - key: sunk.coreweave.com/lock
    operator: Exists
    effect: NoExecute
```

The base values already set it in the three places the 8.x charts read it:
`operator.tolerations` (sunk chart, the SUNK operator),
`slurmCluster.spec.tolerations` (slurm chart, ONE list for the whole control
plane: controller, accounting, rest, syncer, scheduler) and
`login.common.pod.tolerations` (login pods). The NFS server manifest carries
it too. Add it to any other pod you deploy in the cluster.

**Part 2:** GKE system pods must be patched separately after compute nodes join. See Step 7.

## Step 5: Deploy SUNK Operator

The operator values are layered: `helm-values/base/sunk-values.yaml` plus
`helm-values/gke/sunk-values.yaml`. Their merged effect is:

```yaml
imagePullSecrets:
  - name: sunk-registry  # Created in Step 2

nvidia-device-plugin:
  enabled: false  # GKE provides its own NVIDIA device plugin

operator:
  image:
    repository: sunk.cwcr.io/operator
  resources:
    requests: {cpu: 250m, memory: 256Mi}
    limits: {memory: 1Gi}
  tolerations:
    - key: sunk.coreweave.com/lock
      operator: Exists
      effect: NoExecute
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: cloud.google.com/gke-nodepool
                operator: In
                values: ["cpu-4"]  # Replace with your CPU pool name

moco:
  enabled: false  # Installed separately in Step 2
```

Key points:
- **`operator.image.repository` + `imagePullSecrets`**: The operator image defaults to a CoreWeave-internal registry. Outside CoreWeave it is pulled from `sunk.cwcr.io/operator` with the `sunk-registry` secret from Step 2.
- **`nvidia-device-plugin.enabled: false`**: GKE auto-installs NVIDIA drivers and the standard device plugin on GPU node pools. The SUNK device plugin is a CoreWeave fork with custom resource naming that conflicts.
- **Resource reductions**: The default operator requests (8 CPU / 32 Gi) are sized for CoreWeave production nodes and will not fit on e2-standard-4.
- **`operator.affinity`**: The chart default schedules the operator only onto nodes labeled `node.coreweave.cloud/class=cpu`, which do not exist on GKE.
- **No syncer or scheduler here**: In 8.x the sunk chart holds only the operator, its CRDs, the optional NVIDIA device plugin and the optional MOCO operator. The syncer and scheduler are per-cluster Deployments configured in the slurm chart (Step 6).
- **`moco.enabled: false`**: MOCO was installed independently in Step 2.

Deploy:
```bash
helm upgrade --install sunk oci://sunk.cwcr.io/charts/sunk --version 8.3.0 \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/gke/sunk-values.yaml -n sunk
```

## Step 6: Deploy Slurm Chart (CPU-only initially)

This is the most complex step. Every section has GKE-specific adaptations.

The values are layered from two files:
- **`helm-values/base/slurm-values.yaml`**: provider-neutral defaults (dev/test sizing, nsscache disabled).
- **`helm-values/gke/slurm-values.yaml`**: the GKE overlay (node pool affinity, storage classes, GPU driver s6 scripts).

Edit those files for your cluster. The inline example below is their merged CPU-only view.

The deploy command below layers `helm-values/base/slurm-values.yaml` and
`helm-values/gke/slurm-values.yaml`. In 8.x the slurm chart renders one
`SlurmCluster` (named after the Helm release, `slurm`) plus one `NodeSet` per
enabled `compute.nodes.<key>`, and the SUNK operator builds everything else. A
value left unset takes the operator default. The block below is the merged
CPU-only view of the two files (the `gpu-workers` NodeSet, its partition and
the s6 scripts are left out). Edit the files, not this block:

```yaml
# --- Cluster-wide settings (apply to every control-plane component) ---
slurmCluster:
  spec:
    # ONE affinity for controller, accounting, rest, syncer and scheduler
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: cloud.google.com/gke-nodepool
                  operator: In
                  values: ["cpu-4"]  # Replace with your CPU pool name
    # ONE toleration list for the whole control plane
    tolerations:
      - key: sunk.coreweave.com/lock
        operator: Exists
        effect: NoExecute
    sunkImage:
      repository: sunk.cwcr.io/operator  # REQUIRED: image for the syncer and scheduler
    imagePullSecrets:
      - name: sunk-registry              # Created in Step 2

# --- Control Plane Components ---
controller:
  resources:
    requests: {cpu: 250m, memory: 512Mi}
    limits: {memory: 1Gi}
  stateVolume:
    storageClassName: premium-rwo
    size: 5Gi

rest:
  enabled: true  # REQUIRED: slurmrestd is rendered only when this is explicitly true
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}

accounting:
  database:
    backend: moco  # REQUIRED: an empty value falls back to `cwdb`, a CoreWeave-only operator
  resources:
    requests: {cpu: 100m, memory: 256Mi}
    limits: {memory: 512Mi}

# --- Database (MOCO MySQLCluster) ---
database:
  mysqlCluster:
    resources:
      requests: {cpu: 100m, memory: 256Mi}
      limits: {memory: 1Gi}
    persistence:
      storageClassName: premium-rwo
      size: 5Gi

# --- Login pods ---
login:
  groups:
    - name: users        # One shared login pod: slurm-login-users-0
      groupPods: true
      userPods: false
  sshKeyVolume:
    storageClassName: premium-rwo
    size: 1Gi
    accessModes: [ReadWriteOnce]
  common:
    pod:
      resources:
        requests: {cpu: 250m, memory: 512Mi}
        limits: {memory: 2Gi}
      tolerations:
        - key: sunk.coreweave.com/lock
          operator: Exists
          effect: NoExecute
      # Login pods do not inherit slurmCluster.spec.affinity
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: cloud.google.com/gke-nodepool
                    operator: In
                    values: ["cpu-4"]
      volumes:
        - name: shared-home
          nfs:
            server: nfs-server.tenant-slurm.svc.cluster.local
            path: /
      volumeMounts:
        - name: shared-home
          mountPath: /home
    service:
      type: ClusterIP    # Change to LoadBalancer for external SSH access

# --- Compute Nodes ---
compute:
  reservedMemory: "0"
  cacheDropper:
    enabled: false
  # Same NFS volume as the login pods; there is no shared global volume list in 8.x
  volumes:
    - name: shared-home
      nfs:
        server: nfs-server.tenant-slurm.svc.cluster.local
        path: /
  volumeMounts:
    - name: shared-home
      mountPath: /home
  pyxis:
    enabled: true            # Requires the universal seccomp-installer DaemonSet AND
                             # appArmorProfile below. Set to false to skip
                             # --container-image support entirely.
    appArmorProfile: unconfined  # COS enforces AppArmor but ships no `enroot` profile;
                                 # run slurmd unconfined. Privileged slurmd already has
                                 # the caps enroot needs, so this adds no meaningful risk.
    plugstackOptions:
      - container_scope=job
    enrootConfig:
      ENROOT_CACHE_PATH: /var/tmp/enroot-cache/user-$(id -u)
      ENROOT_DATA_PATH: /var/tmp/enroot-data/user-$(id -u)
      ENROOT_TEMP_PATH: /enroot
  securityContext:
    privileged: true         # Required for cgroup management, otherwise "cgroup mountpoint does not align"
  nodes:
    cpu-workers:             # Becomes NodeSet slurm-cpu-workers
      enabled: true
      replicas: 2            # Match your CPU node count
      resources:
        requests: {cpu: "1", memory: 6Gi}
        limits: {memory: 12Gi}  # slurmd reads RealMemory from this cgroup limit
      tolerations: []
      # REQUIRED: a NodeSet without a node affinity is rejected. The chart does
      # not read `nodeSelector` under compute.nodes.
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: cloud.google.com/gke-nodepool
                    operator: In
                    values: ["cpu-4"]

# --- Partitions ---
partitions:
  auto:
    enabled: false           # Otherwise partitions are named <release>-<nodeset>
  cpu-workers:
    enabled: true
    feature: cpu-workers
    config:
      OverSubscribe: "FORCE:2"

# --- SUNK scheduler and syncer (per-cluster Deployments in 8.x) ---
scheduler:
  enabled: true
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}
  scope:
    type: namespace          # The 8.x default is `cluster`
    namespaces: []
  config:
    scheduler:
      name: sunk             # Pods opt in with `spec.schedulerName: sunk`

syncer:
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}

# --- nsscache defaults to ENABLED in 8.x; the kit provisions local users ---
nsscache:
  enabled: false

# --- Munge ---
munge:
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 256Mi}

# --- Slurm config ---
slurmConfig:
  DefMemPerCPU: 2000  # Must fit the cpu-workers memory limit above (see formula below)
```

### Why each adaptation matters

| Setting | Default | GKE override | Reason |
|---------|---------|--------------|--------|
| `slurmCluster.spec.affinity` | requires `node.coreweave.cloud/class=cpu` | `cloud.google.com/gke-nodepool` affinity | The chart default leaves the control plane Pending outside CoreWeave. One affinity covers controller, accounting, rest, syncer and scheduler |
| `slurmCluster.spec.sunkImage.repository` | CoreWeave-internal registry | `sunk.cwcr.io/operator` | The syncer and scheduler run the SUNK operator image; pulled with `slurmCluster.spec.imagePullSecrets` (`sunk-registry`) |
| `accounting.database.backend` | `moco` (an empty value falls back to `cwdb`) | `moco` | `cwdb` is a CoreWeave-only operator; `moco` uses the MOCO operator from Step 2 |
| `rest.enabled` | not rendered | `true` | slurmrestd is deployed only when this is explicitly true |
| `login.groups` | empty (no login pods) | group `users` | Login pods are created per POSIX group; the kit declares one shared pod `slurm-login-users-0` |
| `login.common.service.type` | `LoadBalancer` | `ClusterIP` | ClusterIP + `kubectl port-forward` is the safe default; switch to `LoadBalancer` for external SSH |
| `login.common.pod.affinity` | (none) | `cloud.google.com/gke-nodepool` affinity | Login pods do not inherit `slurmCluster.spec.affinity` |
| `compute.reservedMemory` | "4Gi" | `"0"` | 4Gi subtracted from RealMemory causes negative DefMemPerCPU on small nodes |
| `compute.pyxis.enabled` | true | `true` | Kept on. Requires the seccomp-installer DS AND `appArmorProfile: unconfined` below |
| `compute.pyxis.appArmorProfile` | `localhost/enroot` | `unconfined` | COS ships no `enroot` AppArmor profile; run slurmd unconfined (privileged already covers enroot's caps). An empty value does not clear it |
| `compute.securityContext.privileged` | false | `true` | Required for cgroup management; without it slurmd fails |
| `compute.nodes.*.enabled` | - | `true` | A NodeSet is rendered only for enabled node groups |
| `compute.nodes.*.affinity` | (none) | `cloud.google.com/gke-nodepool` affinity | REQUIRED: a NodeSet without a node affinity is rejected, and the chart does not read `nodeSelector` under `compute.nodes` |
| `slurmConfig.DefMemPerCPU` | 4096 | `2000` | Must fit within node's available memory per CPU (see formula below) |
| `controller.stateVolume.storageClassName` | (none) | `premium-rwo` | GKE has no default StorageClass matching CW expectations; PVC stays Pending without this |
| `partitions.auto.enabled` | enabled | `false` | Auto partitions are named `<release>-<nodeset>`; the kit declares `cpu-workers` and `gpu-workers` explicitly so partition names stay stable |
| `scheduler.scope.type` | `cluster` | `namespace` | Keeps the SUNK pod scheduler scoped to the release namespace |
| `nsscache.enabled` | enabled | `false` | The kit provisions local users; enable it only with a directory (see `configure-sunk-user-auth`) |

### Deploy command

```bash
# Install the enroot seccomp profile on every node BEFORE helm install slurm.
# compute.pyxis.enabled is true; without this DaemonSet, compute pods
# get stuck in Init:CreateContainerError.
kubectl apply -f infrastructure/universal/seccomp-installer-daemonset.yaml
kubectl rollout status -n seccomp-installer ds/seccomp-installer --timeout=120s

# Preflight posture printout — make the security choice visible before install.
echo "About to install SUNK with security posture: capabilities-only (GKE COS, target)."
echo "  Pyxis is ON on GKE: slurmd runs with AppArmor unconfined (COS ships no enroot"
echo "  profile) and the seccomp profile comes from the installer DaemonSet."
echo "  See docs/universal/security-model.md for the per-cloud posture matrix."

helm upgrade --install slurm oci://sunk.cwcr.io/charts/slurm --version 8.3.0 \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/gke/slurm-values.yaml \
  -n tenant-slurm

# The operator builds the cluster. Re-run until READY shows `Ready`.
kubectl get slurmcluster -n tenant-slurm
```

The base values file (`helm-values/base/slurm-values.yaml`) sets `slurmCluster.spec.affinity: null`, which clears the chart's default `node.coreweave.cloud/class=cpu` affinity that would otherwise leave Slurm control-plane pods Pending on GKE; the GKE overlay then sets the `cloud.google.com/gke-nodepool` affinity. If you bypass the base file (e.g., custom values only), set `slurmCluster.spec.affinity` yourself or append `--set-json 'slurmCluster.spec.affinity=null'` to the helm command.

> **Cluster readiness:** `kubectl get slurmcluster -n tenant-slurm` shows one `SlurmCluster` named `slurm` with per-component columns (SLURMCTLD, SYNCER, SCHEDULER, LOGIN, DATABASE, ACCOUNTING, RESTD, ...). It moves from `Bootstrapping` to `Ready` in a few minutes.

> **Syncer secret delay (normal):** After `helm install`, the `slurm-syncer`, `slurm-scheduler` and `slurm-hooksapi` pods will show `CreateContainerConfigError` (`secret "slurm-syncer" not found`) for a few minutes. This is expected. The operator runs a `slurm-jwt-secret-job-<id>` pod that creates the `slurm-syncer` Secret, which requires the controller to be running. Once the Secret exists, the syncer, scheduler and hooks API start automatically. Do not delete or restart them during this window.

> **Image-pull timing (normal):** On freshly created `e2-standard-4`
> nodes, first-time pulls of `ghcr.io/coreweave/slurm-containers/*` images
> (~1 GiB each) take ~1 minute per pod. With 5-7 pods per node that
> compounds to 3-5 minutes of `Init:ContainerCreating` on the first
> deploy. Do not retry or delete pods during this window; subsequent
> deploys reuse the cached layers and start in under a minute.

### DefMemPerCPU sizing

`DefMemPerCPU` controls how much memory Slurm allocates per CPU by default. The chart default of 4096 MB works for large CoreWeave nodes but will exceed the available memory on small GKE nodes, causing jobs to be rejected.

**Formula:**

```
DefMemPerCPU = (node_allocatable_memory_MB - reservedMemory_MB) / cpus_available_to_slurm
```

Where:
- `node_allocatable_memory_MB` = what Kubernetes reports as allocatable (not total)
- `reservedMemory_MB` = the `compute.reservedMemory` value (set to "0" for small nodes)
- `cpus_available_to_slurm` = node vCPUs minus what the compute pod requests

**Examples by node size:**

| Machine type | Allocatable RAM | vCPUs | Compute pod CPU req | Slurm CPUs | Recommended DefMemPerCPU |
|-------------|----------------|-------|--------------------|-----------|-----------------------|
| e2-standard-4 | ~15,000 MB | 4 | 250m | ~3.75 | 100 (conservative) to 3000 |
| e2-standard-8 | ~30,000 MB | 8 | 250m | ~7.75 | 3000-3800 |
| e2-standard-16 | ~62,000 MB | 16 | 250m | ~15.75 | 3800-4000 |
| n2-standard-32 | ~125,000 MB | 32 | 250m | ~31.75 | 4000 (default is fine) |

The base values set `DefMemPerCPU: 100` so basic jobs like `srun hostname` work on any node without specifying `--mem`. The GKE overlay raises the `cpu-workers` memory limit to 12Gi (slurmd reads RealMemory from its cgroup memory limit) and pins `DefMemPerCPU: 2000` for e2-standard-4. For production nodes with 128+ GiB RAM, the chart default of 4096 is appropriate.

## Step 7: Patch GKE System Pods (MANDATORY — do not skip)

This step is not optional. Skipping it is how the GKE verify run
produces 14 test failures in a row: the SUNK operator taints the
compute node the moment the first NodeSet pod schedules, every
GKE-managed system pod without a matching toleration gets evicted,
and `kubectl exec` stops working because `konnectivity-agent` is one
of those pods. Once `kubectl exec` is broken, the whole test suite
and most debugging tools cannot reach the login pod — symptoms look
like unrelated "unable to upgrade connection" errors, DNS failures,
or timeouts on every verification step.

Run this script immediately after `helm install slurm` schedules the
first compute pod, BEFORE running any `kubectl exec` that matters:

```bash
bash infrastructure/gke/patch-gke-tolerations.sh
```

Expected output is a series of `<ns>/<deploy>: patched` lines for
kube-system, cert-manager, moco-system, gmp-system, plus a
MySQLCluster patch in `tenant-slurm`. Any `FAILED to patch` line is
a hard error; investigate before proceeding.

The script patches: `konnectivity-agent(-autoscaler)`,
`kube-dns(-autoscaler)`, `event-exporter-gke`, `l7-default-backend`,
`metrics-server` (dynamically discovered because of its version suffix),
`cert-manager` + its `cainjector`/`webhook`, `moco-controller`,
`gmp-operator`, the `kube-state-metrics` StatefulSet in `gke-managed-cim`,
and the MOCO `MySQLCluster` custom resource in `tenant-slurm`. Strategic
merge patch is attempted first; the script then re-reads
`.spec.template.spec.tolerations` and falls back to an explicit JSON patch
if the lock toleration did not stick (some GKE-managed workloads have
silently no-op'd strategic merges in observed runs). For CRDs whose
`podTemplate` does not support strategic merge (MySQLCluster), it uses a
read-merge-write JSON merge patch.

After the script reports `patched`, wait for rollouts to settle before you
trust `kubectl exec`:

```bash
kubectl rollout status deploy/konnectivity-agent -n kube-system --timeout=180s
kubectl rollout status deploy/kube-dns -n kube-system --timeout=180s
kubectl rollout status sts/kube-state-metrics -n gke-managed-cim --timeout=180s
```

**GKE reverts these patches during cluster upgrades.** If `kubectl exec`
or DNS suddenly stops working after a GKE release-channel upgrade,
re-run this script before anything else. For a long-lived cluster,
wire it into your CD pipeline so it runs on every GKE upgrade.

## Step 8: Install Cloud Monitoring dashboards (default; skip with "skip monitoring")

Run this immediately after SUNK and Slurm are healthy. It is part of
the main deploy flow; the customer does not need to type anything
beyond `--project`. Only skip this step if the user explicitly says
they don't want Cloud Monitoring dashboards.

```bash
bash infrastructure/gke/install-monitoring.sh --project YOUR_PROJECT_ID
```

What it does, idempotently:
- Enables `iamcredentials.googleapis.com` and `monitoring.googleapis.com`.
- Creates the `gmp-reader` GSA with `roles/monitoring.viewer`.
- Binds `gmp-reader` to the `monitoring/default` KSA via Workload
  Identity and annotates the KSA with
  `iam.gke.io/gcp-service-account`. Without this, the GMP frontend
  returns 403 on every query.
- Loops over `infrastructure/observability/*-gcm-dashboard.json` and
  calls `gcloud monitoring dashboards create`, skipping any whose
  `displayName` already exists in the project.

After the script finishes, the dashboards "SUNK: Slurm Cluster
Overview" and "SUNK: Slurm Job Metrics" appear at
`https://console.cloud.google.com/monitoring/dashboards?project=YOUR_PROJECT_ID`.

The JSON files are GCM-native (`mosaicLayout` + `displayName`). They
are NOT Grafana dashboards; loading them into Grafana crashes the
pod. Grafana-format dashboards, if any, live under
`infrastructure/observability/grafana/`.

## Step 9: Install DCGM exporter and Slurm syncer scrape (default; skip with "skip gpu monitoring")

The dashboards from Step 8 query Google Managed Prometheus. Until something
is scraping GPU and Slurm metrics, every panel reads empty. This step wires
both up. Skip only if the user explicitly says they don't want GPU/Slurm
metrics — the dashboards from Step 8 are useless without it.

The DCGM DaemonSet has a `nodeAffinity` for `cloud.google.com/gke-nodepool=gpu`,
so it stays Pending until a GPU pool is added (via
`skills/gke/add-gpu-nodes-to-gke`). That's intentional — the manifest is safe
to apply on a CPU-only cluster and starts emitting metrics the moment a GPU
node joins.

```bash
# DCGM exporter DaemonSet + ConfigMap + Service (GPU metrics)
kubectl apply -f infrastructure/observability/dcgm-exporter.yaml

# GMP PodMonitoring CRDs that scrape DCGM and the Slurm syncer
kubectl apply -f infrastructure/observability/dcgm-podmonitoring.yaml
kubectl apply -f infrastructure/observability/syncer-podmonitoring.yaml
```

What ships:
- `monitoring/dcgm-exporter` — DaemonSet pinned to GPU nodes, emitting
  `DCGM_FI_DEV_GPU_UTIL`, `_GPU_TEMP`, `_POWER_USAGE`, `_FB_USED`,
  `_XID_ERRORS`, etc. on port 9400.
- `monitoring/PodMonitoring/dcgm-exporter` — GMP scrape config for the above.
- `tenant-slurm/PodMonitoring/sunk-syncer` — GMP scrape of the Slurm syncer
  on port 8080, exposing `slurm_node_state`, `slurm_jobs_running`,
  `slurm_scheduler_jobs_submitted`, etc.

If the cluster has no GPU pool yet, the DCGM pod will be `0/0 Pending`. That
is expected; the dashboards will still get the syncer (Slurm) metrics. Once
a GPU pool is added, DCGM auto-schedules and the GPU panels light up.

For provider-agnostic monitoring (EKS/generic), see
`skills/universal/setup-sunk-gpu-monitoring`.

#### What "GPU monitoring" includes by default vs. opt-in

The default Step 9 deliverables on GKE are:

- Cloud Monitoring dashboards (from Step 8)
- DCGM exporter DaemonSet
- GMP PodMonitoring for DCGM and the Slurm syncer

`facebookresearch/gcm` (the GPU Cluster Monitoring chart that surfaces
on-node GPU health as Node conditions) is **NOT** part of the default flow.
Install it only when the user explicitly asks for GCM-style health
checks:

```bash
helm upgrade --install gcm oci://ghcr.io/facebookresearch/charts/gcm \
  -f helm-values/gke/gcm-values.yaml \
  -n kube-system \
  --wait \
  --timeout=5m

bash infrastructure/gke/patch-gcm-for-gke.sh
```

`healthChecks.cluster` in `helm-values/gke/gcm-values.yaml` must match the
Slurm cluster name, which in 8.x is the Helm release name of the slurm chart
(`slurm`).

Verify:

```bash
helm status gcm -n kube-system
kubectl get pods -n kube-system -l app.kubernetes.io/name=gcm
kubectl get node "$GPU_NODE" -o json | jq '.status.conditions[] | select(.type | test("Gcm"))'
```

GCM pods should be Running and the GPU node should show `Gcm*` conditions
with `status: "False"` for problem types (i.e. no problem detected).

## Step 10: Provision the default local user (default; skip with "skip user provisioning")

A SUNK cluster you can't `ssh` into is a demo, not a deploy. This step drops
a single POSIX user onto the login pod with the caller's SSH public key and
registers them with slurmdbd so `sbatch` works without a manual
`sacctmgr add user`. Skip only if the user explicitly says they don't want a
default user, or they're going straight to directory users via
`skills/universal/configure-sunk-user-auth`.

Defaults (override on the command line if needed):
- `--username`: `$USER` from the caller's shell
- `--uid`/`--gid`: `1001`
- `--ssh-key`: `~/.ssh/id_ed25519.pub`, falling back to `~/.ssh/id_rsa.pub`
- `--email`: `<username>@cluster.local`

```bash
SSH_KEY_FILE="$HOME/.ssh/id_ed25519.pub"
[ -f "$SSH_KEY_FILE" ] || SSH_KEY_FILE="$HOME/.ssh/id_rsa.pub"
[ -f "$SSH_KEY_FILE" ] || { echo "no SSH public key found; ask the user for one or skip user provisioning"; exit 1; }

bash infrastructure/universal/add-sunk-user.sh add \
    --username "$USER" --uid 1001 --gid 1001 \
    --email "$USER@cluster.local" \
    --ssh-key "$(cat "$SSH_KEY_FILE")"
```

This handles only login-pod identity. Cross-pod identity on compute pods is a
separate concern - see `skills/universal/bootstrap-sunk-local-user/SKILL.md`,
or `configure-sunk-user-auth` for directory-backed identity (nsscache) across
all pods.

For a one-line login URL once provisioned (after Step 11 verification):

```bash
# If login.common.service.type=ClusterIP (default), port-forward:
kubectl port-forward -n tenant-slurm svc/slurm-login-users 2222:22
# Then: ssh -p 2222 <username>@localhost
```

Switch `login.common.service.type` to `LoadBalancer` in
`helm-values/gke/slurm-values.yaml` if you want a public address instead.

## Step 11: Verification Loop

**Repeat the checks below. If any fail, consult the troubleshooting table. Do not proceed until ALL pass.**

### Check 1: All pods healthy

```bash
kubectl get slurmcluster -n tenant-slurm
kubectl get pods -n tenant-slurm
kubectl get pods -n sunk
```

**Pass condition:** The `slurm` SlurmCluster shows `Ready`, and all pods show `Running` or `Completed`. No `CrashLoopBackOff`, `Error`, or `Pending` (except: syncer/scheduler/hooksapi may show `CreateContainerConfigError` for a few minutes after initial install, which is normal).

| Failure | Consult |
|---------|---------|
| Pods in `Pending` | Troubleshooting: "Compute pods stuck in Pending" |
| `CrashLoopBackOff` on NFS | Troubleshooting: "NFS pod CrashLoopBackOff" |
| `CreateContainerConfigError` after 5+ min | Troubleshooting: "Syncer/scheduler show CreateContainerConfigError" |
| Pods evicted repeatedly | Troubleshooting: "Pods evicted from compute nodes unexpectedly" |

### Check 2: Slurm nodes idle

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo
```

**Pass condition:** All nodes show `idle` state. No nodes in `down`, `drain`, or `unknown`.

| Failure | Action |
|---------|--------|
| `kubectl exec` returns "No agent available" | Run `bash infrastructure/gke/patch-gke-tolerations.sh`, then retry |
| Nodes in `down` or `drain` | Check slurmd logs: `kubectl logs -n tenant-slurm <compute-pod> -c slurmd` |
| No nodes listed | Verify `compute.nodes.cpu-workers.enabled: true` in values |

### Check 3: Job execution works

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname
```

**Pass condition:** Returns the hostname of a compute pod (e.g., `slurm-cpu-workers-000-015`).

| Failure | Action |
|---------|--------|
| `srun` hangs indefinitely | Check munge keys match: `kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- munge -n \| kubectl exec -n tenant-slurm -i <compute-pod> -c slurmd -- unmunge` |
| `error: Unable to allocate resources` | Check `slurmConfig.DefMemPerCPU` is not too high for node size |
| `srun: error: ...Invalid user id` | User auth issue; verify nsscache or use root: `srun --uid=0 --mem=100 hostname` |

### Check 4: Shared filesystem works

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- bash -c 'echo verification-test > /home/v.txt && srun --mem=100 cat /home/v.txt && rm /home/v.txt'
```

**Pass condition:** Prints `verification-test`. This confirms NFS is mounted and accessible from both login and compute nodes.

| Failure | Action |
|---------|--------|
| `/home/v.txt: No such file or directory` | NFS not mounted on compute. Check `compute.volumes` and `compute.volumeMounts` in values |
| `Permission denied` | NFS server pod may need restart, or PVC is full |
| Write succeeds but `srun cat` fails | NFS mounted on login but not compute. Verify `compute.volumes` / `compute.volumeMounts` match `login.common.pod.volumes` / `volumeMounts` |

### Check 5: Dashboards and scrapes are wired up (skip if Step 8 or 9 was skipped)

```bash
# Dashboards exist
gcloud monitoring dashboards list --project YOUR_PROJECT_ID \
  --format='value(displayName)' | grep -E '^SUNK: '

# Slurm syncer scrape target is up (PodMonitoring → GMP)
kubectl run sprobe -n tenant-slurm --rm -i --restart=Never \
  --image=curlimages/curl --timeout=60s \
  --overrides='{"spec":{"tolerations":[{"key":"sunk.coreweave.com/lock","operator":"Exists","effect":"NoExecute"}]}}' \
  -- curl -s --max-time 20 http://slurm-syncer.tenant-slurm.svc:8080/metrics | grep '^slurm_nodes_idle '

# DCGM exporter scrape target is up — only when a GPU pool exists.
kubectl get pod -n monitoring -l app.kubernetes.io/name=dcgm-exporter --no-headers
```

**Pass condition:**
- Both `SUNK: Slurm Cluster Overview` and `SUNK: Slurm Job Metrics` listed.
- `slurm_nodes_idle` line printed with a numeric value.
- DCGM pod is `Running` (or `0/0` if no GPU pool yet — that's expected).

| Failure | Action |
|---------|--------|
| Dashboards missing | Re-run `bash infrastructure/gke/install-monitoring.sh --project YOUR_PROJECT_ID` |
| Syncer scrape returns nothing | Re-apply `infrastructure/observability/syncer-podmonitoring.yaml`; verify `kubectl get pod -l app.kubernetes.io/name=sunk-syncer -n tenant-slurm` is Running |
| DCGM CrashLoopBackOff | Confirm GPU node has the NVIDIA driver mounted at `/home/kubernetes/bin/nvidia` (GKE default; see `skills/universal/setup-sunk-gpu-monitoring`) |

### Check 5b: Run the full example suite (recommended)

Checks 1–5 are the minimal smoke. Several issues caught during real GKE
deployments only surface under the broader matrix in `examples/` — raw-pod
eviction from the lock taint, host-side context propagation, NCCL skip
behavior, etc. Run the full suite from the host once Checks 1–4 are green:

```bash
./examples/run-all.sh \
  --ns=tenant-slurm \
  --login-pod=slurm-login-users-0 \
  --context="$KUBE_CONTEXT"   # gke_<project>_<zone>_<cluster>
```

Expected on a 1-GPU GKE cluster after this skill's fixes:

- `01,02,03,07,08,09,10,11,12,14,16,17,18,04,15` → `PASS`
- `13-nccl-test.sh` → `SKIPPED` (needs `>=2` GPUs; not a failure on a
  1-GPU cluster — see `examples/README.md` for the full prerequisites)
- `19-vscode-tunnel.sh` → not in the default matrix; opt-in via `--only=`
- `FAIL=0`

After the suite finishes, sanity-check there is no leaked state:

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- squeue -a
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo -Nel
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || true
```

Empty `squeue`, all nodes `idle`, and no stuck pods — the suite cleans up
its own jobs and pods on exit, so anything left behind is a real signal.

### Check 6: Default user can SSH and submit (skip if Step 10 was skipped)

```bash
# In one terminal:
kubectl port-forward -n tenant-slurm svc/slurm-login-users 2222:22 &

# In another:
ssh -o StrictHostKeyChecking=no -p 2222 "$USER"@localhost id
ssh -p 2222 "$USER"@localhost srun --mem=100 hostname
```

**Pass condition:** `id` reports `uid=1001(<username>)`; `srun` returns a
compute-pod hostname.

| Failure | Action |
|---------|--------|
| `Permission denied (publickey)` | Re-run Step 10 with the correct `--ssh-key` value |
| `srun: error: ...Invalid user id` | Compute pods don't know about the user. Move to directory users with `configure-sunk-user-auth` (nsscache), which gives every pod the same UIDs |
| `port-forward` cannot connect | Confirm `login.common.service.type` is `ClusterIP` (default) and the login pod is Running |

## Minimum Resource Requirements

### CPU nodes (control plane)

At least **2x e2-standard-4** (4 vCPU, 16 GiB each). Provides ~7.8 allocatable CPU and ~26 GiB total.

| Pod | CPU request | Memory limit |
|-----|-------------|--------------|
| slurmctld | 250m | 1Gi |
| slurmdbd | 100m | 512Mi |
| slurmrestd | 100m | 512Mi |
| slurm-login-users | 250m | 2Gi |
| syncer | 100m | 512Mi |
| scheduler | 100m | 512Mi |
| SUNK operator | 250m | 1Gi |
| NFS server | 100m | 256Mi |
| MOCO MySQL | 100m | 1Gi |
| 2x CPU compute pods | 2 | 24Gi |
| GKE system pods | ~500m | ~1Gi |
| **Total** | **~3.9 CPU** | **~32 Gi** (limits; they overcommit the ~26 GiB allocatable) |

### Storage

| PVC | Size | StorageClass |
|-----|------|--------------|
| Controller state | 5Gi | premium-rwo |
| MySQL data | 5Gi | premium-rwo |
| SSH keys | 1Gi | premium-rwo |
| NFS backing store | 10Gi+ | premium-rwo |

### Resource profiles: minimal vs production

The shipped base and GKE values are sized for dev/test (the Minimal column). For production, raise them in your overlay. Key differences:

| Component | Minimal (dev) | Production |
|-----------|--------------|------------|
| **Node type** | 2x e2-standard-4 | 4+ e2-standard-16 or larger |
| **controller CPU/mem** | 500m / 2Gi | 2000m / 8Gi |
| **accounting CPU/mem** | 100m / 512Mi | 500m / 2Gi |
| **login CPU/mem** | 250m / 1Gi | 1000m / 4Gi |
| **syncer CPU/mem** | 100m / 256Mi | 500m / 1Gi |
| **SUNK operator CPU/mem** | 250m / 1Gi | 1000m / 4Gi |
| **MySQL CPU/mem** | 250m / 1Gi | 1000m / 4Gi |
| **NFS backing PVC** | 10Gi | 100Gi+ |
| **MySQL PVC** | 5Gi | 50Gi+ |
| **compute.reservedMemory** | "0" | "4Gi" |
| **slurmConfig.DefMemPerCPU** | 100 | 4096 |
| **nsscache** | disabled | enabled (with LDAP) |
| **GPU workers** | disabled | enabled |
| **login.common.service.type** | ClusterIP | LoadBalancer |

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `kubectl exec/logs` returns "No agent available" | konnectivity-agent evicted by lock taint | Run `infrastructure/gke/patch-gke-tolerations.sh` |
| slurmd: "cgroup mountpoint does not align" | Missing privileged mode | Set `compute.securityContext.privileged: true` |
| Pyxis pod validation error (seccompProfile) | `/var/lib/kubelet/seccomp/profiles/enroot` missing | Apply `infrastructure/universal/seccomp-installer-daemonset.yaml` and wait for `ds/seccomp-installer` Ready before `helm install slurm` |
| Compute pod stuck `Init:CreateContainerError`, `apparmor profile not found enroot` | COS enforces AppArmor, chart default annotation references a profile COS doesn't ship | Ensure `compute.pyxis.appArmorProfile: unconfined` is in your values. If it still fails, flip `compute.pyxis.enabled: false` and accept that `--container-image` is unavailable |
| Negative DefMemPerCPU, slurmd won't register | Default 4Gi reservedMemory exceeds node capacity | Set `compute.reservedMemory: "0"` and lower `slurmConfig.DefMemPerCPU` |
| Compute pods stuck in Pending | Node group not enabled | Set `compute.nodes.<name>.enabled: true` |
| NodeSet rejected: "either nodeSelector or nodeAffinity must be set" | `compute.nodes.<name>.affinity` missing | Set a node affinity on every NodeSet; the chart does not read `nodeSelector` under `compute.nodes` |
| NFS pod CrashLoopBackOff | Wrong NFS image for GKE COS nodes | Use `itsthenetwork/nfs-server-alpine:12` only |
| Pods evicted from compute nodes unexpectedly | Lock taint applied, pods lack toleration | Add lock taint toleration to every affected pod |
| `ImagePullBackOff` on `sunk-controller-manager`, `slurm-syncer` or `slurm-scheduler` | `sunk-registry` pull secret missing in that namespace, or the image still points at the CoreWeave-internal registry | Create the secret in `sunk` and `tenant-slurm` (Step 2); confirm `operator.image.repository` and `slurmCluster.spec.sunkImage.repository` are `sunk.cwcr.io/operator` |
| MySQL pods fail to start | MOCO controller evicted or cert-manager broken | Run `infrastructure/gke/patch-gke-tolerations.sh`, verify cert-manager pods are running |
| Chart applies CoreWeave node affinity | Base values not loaded, or override stripped | Confirm `helm-values/base/slurm-values.yaml` is in `-f`. If not, append `--set-json 'slurmCluster.spec.affinity=null'` |
| DNS resolution fails inside pods | kube-dns evicted by lock taint | Run `infrastructure/gke/patch-gke-tolerations.sh` |
| No login pod or login Service | `login.groups` is empty | Declare a group under `login.groups` (the kit uses `users`, giving `slurm-login-users-0`) |
| Controller PVC stuck in Pending | No StorageClass set, GKE has no matching default | Set `controller.stateVolume.storageClassName: premium-rwo` |
| Syncer/scheduler/hooksapi show `CreateContainerConfigError` | `slurm-jwt-secret-job` has not created the `slurm-syncer` Secret yet (normal) | Wait a few minutes; do not delete pods. Check progress with `kubectl get slurmcluster -n tenant-slurm` |
| `gcloud container clusters create` fails with `--num-nodes=0` | GKE requires at least 1 node | Use `--num-nodes=$CPU_NODE_COUNT` (minimum 1) |

## Generalizing to Other Environments

The specific values in this skill (e2-standard-4, cpu-4 pool name, premium-rwo, 100 DefMemPerCPU) are examples for a minimal dev cluster. When deploying to a different environment:

- **Node pools**: Replace `cloud.google.com/gke-nodepool` values throughout all Helm values files and the NFS manifest.
- **Machine types**: Larger nodes may not need resource reductions or DefMemPerCPU overrides.
- **Storage**: Replace `premium-rwo` with the appropriate StorageClass. On non-GKE clusters, use whatever CSI driver provides RWO block storage.
- **DefMemPerCPU**: Calculate as (node allocatable memory / number of CPUs available to Slurm). For large nodes, the default 4096 may be fine.
- **reservedMemory**: On nodes with ample RAM, the default 4Gi is appropriate.

The core principles that apply regardless of scale:
1. The lock taint must be tolerated by every pod on compute nodes.
2. CoreWeave-specific defaults must be overridden: the SUNK device plugin and `compute.cacheDropper` off, and `slurmCluster.spec.affinity` plus every NodeSet affinity pointed at your own node labels.
3. `sunk.cwcr.io/operator` with the `sunk-registry` pull secret (`operator.image.repository`, `slurmCluster.spec.sunkImage.repository`) and `accounting.database.backend: moco` are always required outside CoreWeave.
4. NFS or another RWX filesystem is required for shared `/home`.
5. Compute node groups must be explicitly enabled (`enabled: true`).

## Next Steps

After base deployment is verified, add these capabilities:

| Capability | Skill | Description |
|------------|-------|-------------|
| **Helm upgrades** | `skills/universal/upgrade-sunk` | Full upgrade checklist with post-upgrade script for gres.conf, tolerations, and node recovery |
| **User authentication and SSH access** | `skills/universal/configure-sunk-user-auth` | Deploy OpenLDAP, enable nsscache, configure SSH public key injection for multi-user access |
| **GPU workers** | `skills/gke/add-gpu-nodes-to-gke` | Add GPU node pools and configure Slurm gres for GPU scheduling |
| **GPU monitoring** | `skills/universal/setup-sunk-gpu-monitoring` | Deploy DCGM Exporter and configure Prometheus/GMP scraping |
| **GKE system pod patching** | `skills/gke/patch-gke-system-tolerations` | Fix system pods evicted by the SUNK lock taint |
| **SkyPilot integration** | `skills/universal/connect-skypilot-to-sunk` | Submit Slurm jobs via SkyPilot (over SSH to the login node) |
