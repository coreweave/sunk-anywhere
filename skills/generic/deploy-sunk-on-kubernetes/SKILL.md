---
name: deploy-sunk-on-kubernetes
description: >
  Deploy SUNK (Slurm on Kubernetes) on bare-metal, on-premises, or unmanaged
  Kubernetes clusters. Covers kubeadm/manual cluster setup considerations,
  manual NVIDIA device plugin installation, custom storage backends, and
  the universal SUNK deployment steps. Use when asked to "deploy SUNK on
  bare metal", "set up Slurm on Kubernetes", "install SUNK on-prem",
  "deploy SUNK on kubeadm", "deploy SUNK on Rancher", or "install Slurm
  on a self-managed Kubernetes cluster".
---

**Validation in progress on bare-metal and self-managed Kubernetes.**

# Deploy SUNK on Kubernetes (Generic / Bare-Metal / On-Prem)

Deploy SUNK (Slurm on Kubernetes) on any Kubernetes cluster that does not have its own track here: bare-metal, kubeadm, Rancher, or a managed cloud beyond GKE and EKS.

This skill is adapted from the validated GKE deployment guide. The core SUNK configuration is the same across environments; the key differences are: you manage the cluster lifecycle yourself, you must install the NVIDIA device plugin manually, you choose your own storage backend, and you control all DaemonSets directly.

## Optional features — confirm each with the user before any cluster work

**Instruction to the agent (any harness — Claude Code, Codex, Cursor, plain
chat agent):** Read this list to the user and capture a yes/no per item
**before** running any deployment commands. Ask in chat if your harness has
no structured-input tool. **This skill is in validation.** Flag any
environment-specific assumptions and capture user acknowledgement.

1. **NVIDIA device plugin** — required if any GPU nodes. Pick install path: SUNK chart, NVIDIA's official manifest, or Operator. Default: install via SUNK chart.
2. **Storage backends** — pick BOTH: a RWO StorageClass (Ceph RBD, local-path, etc.) AND a RWX backend for `/home` (NFS, CephFS, Lustre, Weka).
3. **Default local user + SSH key** — caller's SSH key, slurmdbd association so `sbatch` works immediately. Default: ON. Opt out: "skip user provisioning".
4. **DCGM exporter + Slurm syncer scrape** — GPU + Slurm metrics into your existing Prometheus stack. Default: ON when GPU present. Opt out: "skip gpu monitoring".
5. **In-cluster Grafana** — kube-prometheus-stack + SUNK dashboards. Default: ON if you don't already have a Prometheus/Grafana. Opt out: "skip monitoring".
6. **Layer-on later (opt-in only)** - directory users via `configure-sunk-user-auth` (nsscache with LDAP or SCIM); SkyPilot via `connect-skypilot-to-sunk`; GCM GPU health checks.

## Prerequisites

### Cluster Requirements

- Kubernetes 1.28+ cluster (kubeadm, Rancher, k3s, or equivalent)
- All nodes running the same Kubernetes version
- `kubectl` access with cluster-admin privileges
- **Helm 3** logged in to the SUNK chart registry. The SUNK and Slurm charts
  and the SUNK operator image are licensed and served from `sunk.cwcr.io`.
  Log in with a CoreWeave API access token: the token is the password and the
  token's email is the username (see
  https://docs.coreweave.com/products/sunk/sunk_anywhere/get-started):
  ```bash
  echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io \
    --username [EMAIL] --password-stdin
  ```
- **cert-manager Helm repo** (needed for MOCO):
  ```bash
  helm repo add jetstack https://charts.jetstack.io
  ```
- **MOCO Helm repo**:
  ```bash
  helm repo add moco https://cybozu-go.github.io/moco/
  ```

### GPU Nodes

- NVIDIA drivers installed on GPU nodes (535+ recommended)
- `nvidia-smi` working on GPU nodes
- NVIDIA Container Toolkit installed (for GPU passthrough to containers)

### Storage

- A StorageClass that provides ReadWriteOnce block storage (Ceph RBD, local-path, NFS-provisioner, etc.)
- A ReadWriteMany solution for shared `/home` (NFS server, CephFS, Lustre, Weka, etc.)

## Step 1: Verify Cluster Health

```bash
# All nodes Ready
kubectl get nodes

# Verify GPU nodes have NVIDIA drivers
kubectl describe node <gpu-node> | grep nvidia.com/gpu

# Verify your StorageClass exists
kubectl get storageclass
```

## Step 2: Install NVIDIA Device Plugin (if needed)

On bare-metal, the NVIDIA device plugin is not pre-installed. You have two options:

### Option A: Install via SUNK chart

```yaml
# In sunk-values.yaml
nvidia-device-plugin:
  enabled: true
```

### Option B: Install separately (more control)

```bash
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm install nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace kube-system \
  --set compatWithCPUManager=true
```

If installing separately, disable it in the SUNK chart:

```yaml
nvidia-device-plugin:
  enabled: false
```

Verify GPUs are visible:

```bash
kubectl describe node <gpu-node> | grep "nvidia.com/gpu"
# Should show: nvidia.com/gpu: N (where N is the GPU count)
```

## Step 3: Create Namespaces and Install Dependencies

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

### cert-manager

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

## Step 4: Deploy Shared Filesystem

SUNK requires shared `/home` across all pods (login and compute).

### In-Cluster NFS (simplest)

Deploy an NFS server pod backed by a PVC from your StorageClass. Replace `YOUR_STORAGE_CLASS` with your actual StorageClass name.

```yaml
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nfs-backing-pvc
  namespace: tenant-slurm
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: YOUR_STORAGE_CLASS
  resources:
    requests:
      storage: 100Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nfs-server
  namespace: tenant-slurm
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nfs-server
  template:
    metadata:
      labels:
        app: nfs-server
    spec:
      tolerations:
        - key: sunk.coreweave.com/lock
          operator: Exists
          effect: NoExecute
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""  # Or target your CPU/infra nodes
      containers:
        - name: nfs-server
          image: itsthenetwork/nfs-server-alpine:12
          ports:
            - {name: nfs, containerPort: 2049}
          env:
            - {name: SHARED_DIRECTORY, value: "/exports"}
          securityContext:
            privileged: true
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: nfs-storage, mountPath: /exports}
      volumes:
        - name: nfs-storage
          persistentVolumeClaim:
            claimName: nfs-backing-pvc
---
apiVersion: v1
kind: Service
metadata:
  name: nfs-server
  namespace: tenant-slurm
spec:
  ports:
    - {name: nfs, port: 2049}
    - {name: mountd, port: 20048}
    - {name: rpcbind, port: 111}
  selector:
    app: nfs-server
  clusterIP: None
```

### External NFS Server

If you have an existing NFS server, skip the in-cluster NFS deployment and reference it directly in your Slurm Helm values. In 8.x the volume is mounted per component, so set it for both the login pods and the compute pods:

```yaml
login:
  common:
    pod:
      volumes:
        - name: shared-home
          nfs:
            server: nfs.example.com
            path: /exports/sunk-home
      volumeMounts:
        - name: shared-home
          mountPath: /home

compute:
  volumes:
    - name: shared-home
      nfs:
        server: nfs.example.com
        path: /exports/sunk-home
  volumeMounts:
    - name: shared-home
      mountPath: /home
```

### Other Shared Filesystems

- **CephFS**: Use the Ceph CSI driver with a ReadWriteMany PVC
- **Lustre**: Mount via s6 bootstrap scripts (see `docs/multi-cloud-notes.md`)
- **Weka**: Mount via s6 bootstrap scripts or Weka CSI driver

## Step 5: Understand the Lock Taint (CRITICAL)

The SUNK operator hardcodes a non-configurable `NoExecute` taint on every Kubernetes node running compute (NodeSet) pods:

```
sunk.coreweave.com/lock=true:NoExecute
```

On bare-metal with shared nodes, this taint evicts every pod that does not tolerate it. Since you control all DaemonSets, you must audit every DaemonSet that runs on compute nodes and add the toleration.

```bash
# List all DaemonSets that could land on compute nodes
kubectl get ds --all-namespaces -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name

# Patch each one
kubectl -n <namespace> patch daemonset <name> --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/tolerations/-",
   "value": {"key": "sunk.coreweave.com/lock", "operator": "Exists", "effect": "NoExecute"}}
]'
```

Common DaemonSets to patch:
- **kube-proxy** (if deployed as DaemonSet)
- **Calico/Cilium/Flannel** (CNI plugin)
- **nvidia-device-plugin** (if deployed separately)
- **node-exporter** (if Prometheus is deployed)
- **Any CSI node drivers**

## Step 6: Deploy SUNK Operator

The operator values are layered: `helm-values/base/sunk-values.yaml` plus
`helm-values/generic/sunk-values.yaml`. Their merged effect is:

```yaml
imagePullSecrets:
  - name: sunk-registry  # Created in Step 3

nvidia-device-plugin:
  enabled: true  # Set to false if you installed the device plugin separately (Step 2, Option B)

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
              - key: node-role.kubernetes.io/cpu  # Replace with your CPU node label
                operator: Exists

moco:
  enabled: false  # Installed separately in Step 3
```

The chart default schedules the operator only onto nodes labeled
`node.coreweave.cloud/class=cpu`, so `operator.affinity` must point at a label
your nodes carry. In 8.x the sunk chart holds only the operator, its CRDs, the
optional NVIDIA device plugin and the optional MOCO operator; the syncer and
scheduler are per-cluster Deployments configured in the slurm chart (Step 7).

Deploy:

```bash
helm upgrade --install sunk oci://sunk.cwcr.io/charts/sunk --version 8.3.0 \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/generic/sunk-values.yaml -n sunk
```

## Step 7: Deploy Slurm Chart

The deploy command below layers `helm-values/base/slurm-values.yaml` and `helm-values/generic/slurm-values.yaml`. Adapt the node labels and storage classes in `helm-values/generic/slurm-values.yaml` to match your cluster (it ships with `REPLACE_ME` placeholders).

In 8.x the slurm chart renders one `SlurmCluster` (named after the Helm release, `slurm`) plus one `NodeSet` per enabled `compute.nodes.<key>`, and the SUNK operator builds everything else. A value left unset takes the operator default. The merged view of the two files is:

```yaml
slurmCluster:
  spec:
    # ONE affinity for controller, accounting, rest, syncer and scheduler
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: node-role.kubernetes.io/cpu  # Replace with your CPU node label
                  operator: Exists
    # ONE toleration list for the whole control plane
    tolerations:
      - key: sunk.coreweave.com/lock
        operator: Exists
        effect: NoExecute
    sunkImage:
      repository: sunk.cwcr.io/operator  # REQUIRED: image for the syncer and scheduler
    imagePullSecrets:
      - name: sunk-registry              # Created in Step 3

controller:
  resources:
    requests: {cpu: 250m, memory: 512Mi}
    limits: {memory: 1Gi}
  stateVolume:
    storageClassName: YOUR_STORAGE_CLASS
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

database:
  mysqlCluster:
    resources:
      requests: {cpu: 100m, memory: 256Mi}
      limits: {memory: 1Gi}
    persistence:
      storageClassName: YOUR_STORAGE_CLASS
      size: 5Gi

login:
  groups:
    - name: users        # One shared login pod: slurm-login-users-0
      groupPods: true
      userPods: false
  sshKeyVolume:
    storageClassName: YOUR_STORAGE_CLASS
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
                  - key: node-role.kubernetes.io/cpu
                    operator: Exists
      volumes:
        - name: shared-home
          nfs:
            server: nfs-server.tenant-slurm.svc.cluster.local
            path: /
      volumeMounts:
        - name: shared-home
          mountPath: /home
    service:
      type: ClusterIP  # Or LoadBalancer if you have a load balancer controller

compute:
  reservedMemory: "0"  # Adjust based on your node size
  cacheDropper:
    enabled: false
  volumes:
    - name: shared-home
      nfs:
        server: nfs-server.tenant-slurm.svc.cluster.local
        path: /
  volumeMounts:
    - name: shared-home
      mountPath: /home
  pyxis:
    enabled: true  # On by default in 8.x; see "Enroot/Pyxis" below for the node prerequisites
  securityContext:
    privileged: true
  nodes:
    cpu-workers:         # Becomes NodeSet slurm-cpu-workers
      enabled: true
      replicas: 2
      resources:
        requests: {cpu: 250m, memory: 256Mi}
        limits: {memory: 512Mi}
      tolerations: []
      # REQUIRED: a NodeSet without a node affinity is rejected. The chart does
      # not read `nodeSelector` under compute.nodes.
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: node-role.kubernetes.io/cpu  # Replace with your CPU node label
                    operator: Exists
    gpu-workers:         # Becomes NodeSet slurm-gpu-workers
      enabled: true    # Set to false if no GPU nodes
      replicas: 1
      gresGpu: "a100:1"  # Adjust for your GPU type and count
      resources:
        requests:
          cpu: 250m
          memory: 256Mi
          nvidia.com/gpu: "1"
        limits:
          memory: 512Mi
          nvidia.com/gpu: "1"
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: node-role.kubernetes.io/gpu  # Replace with your GPU node label
                    operator: Exists

partitions:
  auto:
    enabled: false       # Otherwise partitions are named <release>-<nodeset>
  cpu-workers:
    enabled: true
    feature: cpu-workers
  gpu-workers:
    enabled: true
    feature: gpu-workers

scheduler:
  enabled: true
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}
  scope:
    type: namespace      # The 8.x default is `cluster`
    namespaces: []
  config:
    scheduler:
      name: sunk         # Pods opt in with `spec.schedulerName: sunk`
      gpuTypes:
        NVIDIA_A100: a100  # Map your GPU types to Slurm GRES names

syncer:
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}

nsscache:
  enabled: false  # Defaults to ENABLED in 8.x; the kit provisions local users

munge:
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 256Mi}

slurmConfig:
  DefMemPerCPU: 100  # Adjust for your node size (see GKE skill for sizing formula)
```

Replace `YOUR_STORAGE_CLASS` (`REPLACE_ME` in the shipped file) with your actual StorageClass name throughout, and set `gresGpu` for your GPUs.

Pyxis is enabled in the base values, so install the enroot seccomp profile on every node before installing the chart (and see "Enroot/Pyxis" below for the AppArmor requirement):

```bash
kubectl apply -f infrastructure/universal/seccomp-installer-daemonset.yaml
kubectl rollout status -n seccomp-installer ds/seccomp-installer --timeout=120s
```

Deploy:

```bash
# Preflight posture printout — make the security choice visible before install.
echo "About to install SUNK with security posture: capabilities-only (generic K8s, target)."
echo "  Confirm your kubelet runs pods with cgroup-namespace=pod (k3s default;"
echo "  stock EKS AL2023 does NOT — fall back to the EKS skill there)."
echo "  Ubuntu 24.04 required for the NVIDIA enroot AppArmor profile."
echo "  See docs/universal/security-model.md for the per-cloud posture matrix"
echo "  and the customer-DIY section."

helm upgrade --install slurm oci://sunk.cwcr.io/charts/slurm --version 8.3.0 \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/generic/slurm-values.yaml \
  -n tenant-slurm

# The operator builds the cluster. Re-run until READY shows `Ready`.
kubectl get slurmcluster -n tenant-slurm
```

> **Syncer secret delay (normal):** After `helm install`, the `slurm-syncer`,
> `slurm-scheduler` and `slurm-hooksapi` pods show
> `CreateContainerConfigError` (`secret "slurm-syncer" not found`) for a few
> minutes while the operator's `slurm-jwt-secret-job-<id>` pod creates the
> `slurm-syncer` Secret. Do not delete or restart them during this window.

> **Image-pull timing (normal):** First-time pulls of
> `ghcr.io/coreweave/slurm-containers/*` images (~1 GiB each) take
> ~1 minute per pod. With 5-7 pods per node that compounds to 3-5
> minutes of `Init:ContainerCreating` on the first deploy; subsequent
> deploys reuse the cached layers and start in under a minute. Do not
> retry or delete pods during this window.

## Step 8: Patch System DaemonSets

Audit and patch every DaemonSet that runs on compute nodes:

```bash
# List all DaemonSets
kubectl get ds --all-namespaces

# Patch each one that needs to run on compute nodes
for ns_ds in "kube-system kube-proxy" "kube-system your-cni-daemonset" "kube-system nvidia-device-plugin"; do
  ns=$(echo $ns_ds | cut -d' ' -f1)
  ds=$(echo $ns_ds | cut -d' ' -f2)
  kubectl -n $ns patch daemonset $ds --type=json -p='[
    {"op": "add", "path": "/spec/template/spec/tolerations/-",
     "value": {"key": "sunk.coreweave.com/lock", "operator": "Exists", "effect": "NoExecute"}}
  ]' 2>/dev/null && echo "Patched $ns/$ds" || echo "Skipped $ns/$ds"
done
```

Also patch cert-manager and moco-controller as shown in the provider-specific skills.

## Bare-Metal Specific Features

### InfiniBand

If your nodes have InfiniBand, configure IB resources in compute values:

```yaml
compute:
  nodes:
    gpu-workers:
      resources:
        requests:
          rdma/rdma_shared_device_a: "1"
        limits:
          rdma/rdma_shared_device_a: "1"
```

Adjust IB device names and resource names to match your RDMA device plugin configuration.

### Topology Configuration

SUNK 8.2 and later generate `topology.yaml` from Kubernetes Node labels (`compute.generateTopology`, default `true`). Up to 8.3 the operator reads only the CoreWeave topology labels, so off-CoreWeave no node carries them and the generated topology holds no nodes. Jobs still run (the chart default is `TopologyParam: TopoOptional`), but Slurm places them without any knowledge of your fabric.

From SUNK 8.4.0, `compute.topologyLabels` names the Node labels to build the topology from:

```yaml
compute:
  topologyLabels:
    # Switch levels for topology/tree, top level first (1 to 3 label keys)
    tree:
      - topology.kubernetes.io/zone
      - topology.example.com/rack
    # One label key whose value names a node's block, for topology/block
    block: topology.example.com/nvlink-domain
```

Label the nodes first, with whatever keys describe your fabric:

```bash
kubectl label node <node> topology.example.com/rack=rack-1
```

How the operator uses the labels:

- A node that is missing one of the `tree` labels is left out of the tree. If no node carries a configured label, the operator logs `no nodes carry a configured topology label`.
- Label values become Slurm switch and block names. Characters other than letters, digits, `_` and `-` are replaced with `-`, and a switch below the top level is named after every level down to it, joined with `.` (`zone-a`, then `zone-a.rack-1`).
- Setting only `tree` or only `block` leaves the other on the CoreWeave labels.
- `slurmConfig.TopologyPlugin` (`topology/tree`, `topology/block` or `topology/flat`) picks which generated topology is the default. The chart default is `topology/tree`.
- Label or value changes reach Slurm when `slurmctld` reloads the file. The watch sidecar (`controller.watch.enabled`, on by default) does that; with it disabled, run `scontrol reconfigure`.
- Changing the number of `tree` levels while the top-level switch names stay the same does not converge: Slurm does not turn a switch that holds nodes into a parent, so nodes stay on their previous switches.

Check the result from the login pod:

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- scontrol show topology
```

On SUNK 8.3 and earlier, or for a fabric the labels cannot describe, write the file yourself: set `compute.generateTopology: false` and supply `topology.yaml` through the ConfigMap named in `controller.etcConfigMap`.

### Enroot/Pyxis

Pyxis (`srun --container-image=...`) is enabled by default in 8.x and in the base values. With the profiles left unset, the operator applies the `localhost/enroot` AppArmor profile and the `profiles/enroot` seccomp profile to the compute pods, so every compute node needs both:

- **Seccomp**: apply `infrastructure/universal/seccomp-installer-daemonset.yaml` before `helm install slurm` (shown in Step 7).
- **AppArmor**: on nodes that enforce AppArmor, load the `enroot` profile (`infrastructure/universal/apparmor-installer-daemonset.yaml`), or run slurmd unconfined:

```yaml
compute:
  pyxis:
    enabled: true
    appArmorProfile: unconfined  # An empty value does not clear the default profile
```

To turn container support off entirely, set `compute.pyxis.enabled: false`.

## Verification

Follow the same verification steps as managed provider deployments:

0. **Cluster ready**: `kubectl get slurmcluster -n tenant-slurm` shows the `slurm` SlurmCluster as `Ready`
1. **All pods healthy**: `kubectl get pods -n tenant-slurm` and `kubectl get pods -n sunk`
2. **Slurm nodes idle**: `kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo`
3. **Job execution works**: `kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname`
4. **GPU jobs work** (if GPU nodes): `kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --gres=gpu:1 --mem=100 nvidia-smi`
5. **Shared filesystem works**: Write from login, read from compute via `srun`

## Next Steps

| Capability | Skill |
|------------|-------|
| **Helm upgrades** | `skills/universal/upgrade-sunk` |
| **User authentication** | `skills/universal/configure-sunk-user-auth` |
| **GPU monitoring** | `skills/universal/setup-sunk-gpu-monitoring` |
| **SkyPilot integration** | `skills/universal/connect-skypilot-to-sunk` |
