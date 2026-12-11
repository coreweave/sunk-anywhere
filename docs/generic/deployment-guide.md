# Bare-Metal / Generic Kubernetes Deployment Guide

**Validation in progress on bare-metal and self-managed Kubernetes.**

End-to-end guide for deploying SUNK (Slurm on Kubernetes) on any Kubernetes cluster without its own track here: bare-metal, self-managed, or another managed cloud. For architecture details, see [../universal/architecture.md](../universal/architecture.md). For provider-specific adaptations, see [generic-adaptations.md](generic-adaptations.md).

---

## Prerequisites

### Tools

- **kubectl**
- **Helm 3**
- A running Kubernetes cluster (kubeadm, Rancher, or your preferred installer), version 1.28+

The SUNK and Slurm charts are licensed. Reach out to CoreWeave at
<sunk@coreweave.com> for access. The charts and the SUNK operator image are
pulled from the OCI registry `sunk.cwcr.io`: the password is your CoreWeave API
access token and the username is the token's email.

```bash
# SUNK release to install (the sunk and slurm charts share one version)
export SUNK_VERSION=8.3.0

# Log in to the SUNK chart registry
echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io --username [EMAIL] --password-stdin

# cert-manager and MOCO are installed from their own repos
helm repo add jetstack https://charts.jetstack.io
helm repo add moco https://cybozu-go.github.io/moco/
helm repo update
```

### Cluster Requirements

- All nodes running the same Kubernetes version (1.28+)
- NVIDIA GPU drivers installed on GPU nodes
- NVIDIA container toolkit configured
- A StorageClass available for PVCs (Ceph, NFS-provisioner, local-path, etc.)

---

## Step 1: Install the NVIDIA Device Plugin

On bare-metal, you manage the NVIDIA device plugin yourself.

Install the standard NVIDIA device plugin:

```bash
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm install nvidia-device-plugin nvdp/nvidia-device-plugin --namespace kube-system
```

Or enable it via the SUNK chart (`helm-values/generic/sunk-values.yaml` already sets this; set it to `false` if you installed the standard plugin above):

```yaml
nvidia-device-plugin:
  enabled: true
```

---

## Step 2: Create Namespaces and Install Dependencies

```bash
kubectl create namespace sunk
kubectl create namespace tenant-slurm
kubectl create namespace moco-system
kubectl create namespace cert-manager
kubectl create namespace monitoring
```

### Registry pull secret

The SUNK operator image is pulled from `sunk.cwcr.io`. Create the `sunk-registry` pull secret in each namespace a chart is installed into (the base values reference it by name):

```bash
for ns in sunk tenant-slurm; do
  kubectl create secret docker-registry sunk-registry --namespace "$ns" \
    --docker-server=sunk.cwcr.io --docker-username=[EMAIL] --docker-password=[API-ACCESS-TOKEN]
done
```

### cert-manager

```bash
helm install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --set crds.enabled=true
```

### MOCO MySQL Operator

```bash
helm install moco moco/moco --namespace moco-system
```

---

## Step 3: Deploy Shared Storage

Slurm requires a shared `/home` filesystem. Options for bare-metal:

**Dev/test:** In-cluster NFS server (see `infrastructure/nfs-server.yaml`).

**Production:** External NFS server, Weka, or Lustre.

For the in-cluster NFS server:

```bash
kubectl apply -f infrastructure/nfs-server.yaml
kubectl wait --for=condition=available deployment/nfs-server \
  -n tenant-slurm --timeout=120s
```

---

## Step 4: Deploy the SUNK Operator

Review `helm-values/base/sunk-values.yaml` and `helm-values/generic/sunk-values.yaml`:

- Enable or disable the NVIDIA device plugin (`nvidia-device-plugin.enabled`) based on your setup
- Adjust `operator.resources` for your node sizes
- Set `operator.affinity` to your CPU node label (the chart default requires `node.coreweave.cloud/class=cpu`)
- MOCO stays disabled (`moco.enabled: false`, installed separately in Step 2)

```bash
helm upgrade --install sunk oci://sunk.cwcr.io/charts/sunk --version "$SUNK_VERSION" \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/generic/sunk-values.yaml \
  -n sunk
```

---

## Step 5: Deploy the Slurm Chart

Review `helm-values/base/slurm-values.yaml` and `helm-values/generic/slurm-values.yaml`, and replace every `REPLACE_ME`. Key settings:

- `controller.stateVolume.storageClassName`, `login.sshKeyVolume.storageClassName` and `database.mysqlCluster.persistence.storageClassName`: `<your-storage-class>`
- `slurmCluster.spec.affinity`: one node affinity for the whole control plane, using your CPU node label
- `login.common.pod.affinity`: login pods do not inherit `slurmCluster.spec.affinity`
- `compute.nodes.<name>.affinity`: required on every NodeSet (a NodeSet without node affinity is rejected)
- `compute.nodes.gpu-workers.gresGpu`: your GPU type and count (e.g. `a100:8`)
- Lock taint toleration in `slurmCluster.spec.tolerations` and `login.common.pod.tolerations` (set in the base values)
- `accounting.database.backend: moco` (set in the base values)
- `compute.securityContext.privileged: true` (set in the base values)

The Helm release name is the Slurm cluster name, so keep the release name `slurm`: the resource names in this guide (`slurm-controller`, `slurm-login-users-0`, ...) derive from it.

```bash
helm upgrade --install slurm oci://sunk.cwcr.io/charts/slurm --version "$SUNK_VERSION" \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/generic/slurm-values.yaml \
  -n tenant-slurm
```

The chart creates a `SlurmCluster` and one `NodeSet` per enabled `compute.nodes` entry; the SUNK operator builds the rest. Right after the install, the `slurm-syncer`, `slurm-scheduler` and `slurm-hooksapi` pods show `CreateContainerConfigError` (`secret "slurm-syncer" not found`) for a few minutes until the `slurm-jwt-secret-job` pod finishes. This is normal.

---

## Step 6: Patch System DaemonSets

On bare-metal you control all DaemonSets. Audit every DaemonSet running on compute nodes and add the lock taint toleration:

```bash
# List all DaemonSets that could land on GPU/compute nodes
kubectl get ds --all-namespaces -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name

# Patch each one that runs on compute nodes
kubectl -n <namespace> patch daemonset <name> --type=json -p='[
  {"op": "add", "path": "/spec/template/spec/tolerations/-",
   "value": {"key": "sunk.coreweave.com/lock", "operator": "Exists", "effect": "NoExecute"}}
]'
```

---

## Step 7: Verify the Deployment

```bash
# READY shows `Ready` once every component is up
kubectl get slurmcluster -n tenant-slurm
kubectl get pods -n tenant-slurm
kubectl get pods -n sunk
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname
```

---

## See Also

- [Generic Adaptations](generic-adaptations.md)
- [Architecture](../universal/architecture.md)
- [Helm Values Reference](../universal/helm-values-reference.md)
- [General Troubleshooting](../universal/troubleshooting.md)
