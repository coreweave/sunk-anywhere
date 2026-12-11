# SUNK Architecture

SUNK (Slurm on Kubernetes) runs each Slurm "node" as a Kubernetes pod, turning a Kubernetes cluster into a Slurm cluster. This document maps every component, explains where things land, and describes the lock taint mechanism.

## Component Map

SUNK is deployed via two Helm charts plus a handful of infrastructure manifests. Both charts are published at the same version as the SUNK release (for example `8.3.0`).

### Helm chart: `oci://sunk.cwcr.io/charts/sunk` (SUNK Operator)

| Component | Pod name pattern | Role |
|-----------|-----------------|------|
| SUNK Operator | `sunk-controller-manager-*` | Watches `SlurmCluster` and `NodeSet` resources, builds every Slurm component from them, manages compute pod lifecycle, applies the lock taint to nodes running compute pods |

The chart also installs the CRDs (`slurmclusters`, `nodesets`, `nodeslices`) and can optionally install the NVIDIA device plugin and MOCO (both disabled in the kit's base values).

### Helm chart: `oci://sunk.cwcr.io/charts/slurm` (Slurm)

The chart renders one `SlurmCluster` resource (named after the Helm release, which is also the Slurm cluster name) and one `NodeSet` per enabled `compute.nodes.<key>`. The SUNK operator builds everything below from those resources, in the Slurm namespace. A value left unset takes the operator default.

| Component | Pod name pattern | Role |
|-----------|-----------------|------|
| Controller | `slurm-controller-*` | Runs `slurmctld`. Deployment with a PVC (`slurm-slurmctld-state`) for persistent state |
| Accounting | `slurm-accounting-*` | Runs `slurmdbd`. Connects to MySQL for job accounting |
| REST API | `slurm-restd-*` | Runs `slurmrestd`. HTTP API for programmatic job submission. Created only when `rest.enabled: true` |
| Login | `slurm-login-users-0` | SSH entry point. Runs `sshd` plus Slurm client tools. Users land here. One StatefulSet per entry in `login.groups` (the kit declares the group `users`) |
| Compute (NodeSet) | `slurm-<nodeset>-<NNN>-<NNN>` (e.g. `slurm-cpu-workers-000-015`) | Runs `slurmd`. One pod per Slurm "node". Each is scheduled onto a Kubernetes node |
| Munge | sidecar in each pod | Shared-secret authentication between all Slurm daemons |
| Syncer | `slurm-syncer-*` | Bidirectional state sync between Slurm and Kubernetes. Source of the Slurm metrics (see the [monitoring guide](monitoring-guide.md)) |
| Pod Scheduler | `slurm-scheduler-*` | Allows native Kubernetes pods to be scheduled through Slurm (set `schedulerName` on the pod spec; the kit pins the name to `sunk`) |
| Hooks API | `slurm-hooksapi-*` | Deployment and Service created by the operator alongside the syncer and scheduler |
| JWT Secret Job | `slurm-jwt-secret-job-*` | One-shot Job run by the operator that creates the `slurm-syncer` Secret used by the syncer, scheduler and hooks API |
| Cleanup Completing | `slurm-cleanup-completing-*` | Deployment that cleans up after completing Slurm jobs |
| nsscache (optional) | `slurm-nsscache-*` | Deployment that syncs directory users (LDAP or SCIM). Created only when `nsscache.enabled: true` |
| MySQL | `moco-slurm-0` | MOCO `MySQLCluster` named `slurm`, created when `accounting.database.backend: moco` |

`kubectl get slurmcluster -n tenant-slurm` shows per-component readiness; the READY column reads `Ready` once the operator has finished building the cluster.

### Infrastructure (not Helm-managed)

| Component | Manifest | Role |
|-----------|----------|------|
| NFS Server | `infrastructure/nfs-server.yaml` | In-cluster userspace NFS backed by a persistent volume. Provides shared `/home` across all pods |
| System Pod Toleration Patch | `infrastructure/patch-*-tolerations.sh` | Patches provider-managed system pods to survive the lock taint (see below) |
| OpenLDAP (optional) | `infrastructure/openldap.yaml` | Lightweight LDAP for multi-user identity. Feeds nsscache for UID/GID resolution |

### Dependencies (third-party)

| Component | Namespace | Role |
|-----------|-----------|------|
| cert-manager | `cert-manager` | TLS certificate management. Required by MOCO |
| MOCO | `moco-system` | MySQL operator. Manages the MySQL instance used by Slurm accounting (`slurmdbd`) |
| NVIDIA device plugin | `kube-system` | Exposes `nvidia.com/gpu` resources to the Kubernetes scheduler. Some providers install this automatically on GPU node pools; others require manual installation |

## Namespace Layout

```
kube-system          Provider system pods, NVIDIA device plugin
cert-manager         cert-manager controller, cainjector, webhook
moco-system          MOCO MySQL operator
sunk                 SUNK operator
tenant-slurm         Everything Slurm: controller, login, compute, REST,
                     accounting, syncer, pod scheduler, hooks API,
                     NFS server, MySQL instance, JWT secret job
monitoring           DCGM Exporter, monitoring CRDs (optional)
```

The SUNK operator lives in `sunk`. Everything it builds for a Slurm cluster, including the per-cluster syncer and pod scheduler, lives in `tenant-slurm`. This separation keeps the cluster-wide operator and CRDs isolated from the tenant workload.

## The Lock Taint

The lock taint is the single most important thing to understand about SUNK on shared infrastructure. On CoreWeave, compute nodes are dedicated, so it is invisible. On other providers with shared node pools, it breaks the cluster if you do not plan for it.

### What happens

When the SUNK operator schedules a compute pod onto a Kubernetes node, it applies a `NoExecute` taint:

```
sunk.coreweave.com/lock=true:NoExecute
```

`NoExecute` means every pod on that node that does not tolerate this taint gets evicted immediately. On shared node pools, that includes critical system pods (DNS, connectivity agents, certificate managers, metrics collectors, etc.). The exact pods affected depend on your provider. See the provider-specific adaptations docs for details.

### The fix (two parts)

**Part 1: Tolerate the taint in Helm values.** Every SUNK and Slurm pod must include:

```yaml
tolerations:
  - key: sunk.coreweave.com/lock
    operator: Exists
    effect: NoExecute
```

There are three places to set it: `operator.tolerations` in the sunk chart, `slurmCluster.spec.tolerations` in the slurm chart (one list for the whole control plane: controller, accounting, REST, syncer, scheduler), and `login.common.pod.tolerations` for login pods. The NFS server and any other pod you deploy need it too. The `helm-values/` files in this repo already include these tolerations.

**Part 2: Patch provider system pods.** Provider-managed system deployments and DaemonSets do not know about the SUNK taint. Run the appropriate patch script for your provider after compute pods join. Providers may revert these patches during cluster upgrades, so re-run the script if connectivity or DNS breaks after an upgrade.

### Lock taint lifecycle

1. Compute pod gets scheduled onto a Kubernetes node.
2. SUNK operator applies `sunk.coreweave.com/lock=true:NoExecute` to that node.
3. Any pod without a matching toleration is evicted.
4. When the Slurm job completes and the compute pod is removed, the taint is removed.

## Data Flow

```
User
  |
  | SSH
  v
Login Pod (slurm-login-users-0)
  |
  | Slurm RPC
  v
Controller Pod (slurm-controller-*)  <-->  Accounting Pod (slurmdbd)  <-->  MySQL (MOCO, moco-slurm-0)
  |
  | Slurm RPC
  v
Compute Pods (slurm-<nodeset>-NNN-NNN)  <-->  NFS Server (shared /home)
  ^
  |
SUNK Operator (builds the cluster from SlurmCluster + NodeSets, applies lock taint)
  |
Syncer (bidirectional Slurm <-> K8s state sync)
```

## Storage

| Volume | Type | Mount | Purpose |
|--------|------|-------|---------|
| Shared home | NFS (in-cluster server or managed NFS) | `/home` on login and compute pods (`login.common.pod.volumes` and `compute.volumes`) | User home directories, job scripts, shared data |
| Controller state | PVC `slurm-slurmctld-state` (provider StorageClass) | Controller pod | Persistent Slurm state across restarts |
| MySQL data | PVC `mysql-data-moco-slurm-0` (provider StorageClass) | MOCO MySQL pod | Slurm accounting database |
| SSH keys | PVC `slurm-ssh-host-keys` (provider StorageClass) | Login pod | Host keys for consistent SSH fingerprints |

The in-cluster NFS server bridges the `ReadWriteOnce` limitation of most block storage by exposing a single persistent volume as a network filesystem accessible by all pods. For production, use a managed NFS service (Google Filestore, Amazon EFS) or a customer-provided parallel filesystem (Weka, Lustre) instead of the in-cluster NFS server.
