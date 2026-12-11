# GKE Adaptations

These are the settings that differ from a CoreWeave deployment when running SUNK on GKE. Each has a reason tied to GKE infrastructure.

## Helm Value Overrides

| Setting | Chart default | GKE override | Why |
|---------|--------------|--------------|-----|
| `slurmCluster.spec.affinity` | requires `node.coreweave.cloud/class=cpu` | `cloud.google.com/gke-nodepool` in `cpu-4` | One affinity for the whole control plane. The base values clear the CoreWeave default (`affinity: null`) and the GKE overlay targets the CPU node pool |
| `login.common.pod.affinity` | (unset) | `cloud.google.com/gke-nodepool` in `cpu-4` | Login pods do not inherit `slurmCluster.spec.affinity` |
| `slurmCluster.spec.sunkImage.repository` | `images.coreweave.com/cluster-images/sunk/operator` | `sunk.cwcr.io/operator` | The syncer and scheduler run the SUNK operator image; the default registry is CoreWeave-internal |
| `slurmCluster.spec.imagePullSecrets` | `[]` | `[sunk-registry]` | Pull secret for `sunk.cwcr.io`, created in the Slurm namespace before install |
| `operator.image.repository` + `imagePullSecrets` (sunk chart) | CoreWeave-internal registry, no pull secret | `sunk.cwcr.io/operator`, `[sunk-registry]` | Same registry and pull secret for the operator itself |
| `operator.affinity` (sunk chart) | requires `node.coreweave.cloud/class=cpu` | `cloud.google.com/gke-nodepool` in `cpu-4` | The CoreWeave label does not exist on GKE |
| `nvidia-device-plugin.enabled` (sunk chart) | `false` | `false` | GKE auto-installs its own NVIDIA device plugin on GPU node pools. The SUNK device plugin is a CoreWeave fork with custom resource naming that conflicts with GKE's plugin |
| `accounting.database.backend` | `moco` | `moco` | Same as the chart default, but always written out: an empty value (for example after `helm upgrade --reuse-values` from older values) falls back to the CoreWeave-only `cwdb` backend |
| `rest.enabled` | `false` | `true` | slurmrestd is created only when this is explicitly `true` |
| `login.groups` | `[]` | one group `users` (`groupPods: true`, `userPods: false`) | Login pods are created per group; an empty list means no login pods. The kit gets one shared login pod, `slurm-login-users-0` |
| `login.common.service.type` | `LoadBalancer` | `ClusterIP` | `kubectl port-forward` is the safe default. Set `LoadBalancer` for external SSH |
| `login.sshKeyVolume.accessModes` | `ReadWriteMany` | `ReadWriteOnce` | Enough for a single shared login pod and works on GCE Persistent Disk classes |
| `nsscache.enabled` | `true` | `false` | The kit provisions local users. Enable it only with a directory to sync from |
| `partitions.auto.enabled` | `true` | `false` | Auto partitions are named `<release>-<nodeset>`. The kit declares `partitions.cpu-workers` and `partitions.gpu-workers` so partition names do not depend on the release name |
| `scheduler.scope.type` | `cluster` | `namespace` | Keeps the pod scheduler scoped to the Slurm namespace |
| `scheduler.config.scheduler.name` | `<release>-scheduler` | `sunk` | Pods opt in with `spec.schedulerName: sunk` |
| `compute.reservedMemory` | `"4Gi"` | `"0"` | Subtracting 4 GiB from small GKE nodes makes `DefMemPerCPU` go negative, so jobs get rejected |
| `compute.pyxis.enabled` | `true` | `true` (with overrides) | Kept on. See the `appArmorProfile` row below for the AppArmor workaround |
| `compute.pyxis.appArmorProfile` | `localhost/enroot` | `unconfined` | COS enforces AppArmor but ships no `enroot` profile; installing one via nsenter DaemonSet is fragile on COS. Customers run with `unconfined` in the field; combined with the already-privileged slurmd this adds no meaningful risk. An empty value does not clear the default |
| `compute.pyxis.plugstackOptions` | (unset) | `[container_scope=job]` | One enroot container reused across all srun steps in a job. Faster, and matches what customers use in production |
| `compute.pyxis.enrootConfig` | (unset) | per-user paths under `/var/tmp`, `ENROOT_TEMP_PATH=/enroot` | Keeps per-user cache/data from colliding; moves the TEMP path off container rootfs |
| `compute.s6.enroot-dirs` | (unset) | oneshot `mkdir -p` with mode 1777 | Creates the enroot parent dirs on pod start; without it, the first `--container-image` job fails with "No such file or directory" |
| seccomp-installer DaemonSet | (must be applied pre-install) | applied | Universal DS at `infrastructure/universal/seccomp-installer-daemonset.yaml` installs `/var/lib/kubelet/seccomp/profiles/enroot` on every node; COS's `/var/lib/kubelet` is writable so this works unchanged |
| `compute.securityContext.privileged` | unset (operator default: capabilities `SYS_NICE`, `SYS_ADMIN`, `SYS_PTRACE`, `SYSLOG`, `SYS_RESOURCE`) | `true` | Required for cgroup management. Without it, `slurmd` fails with "cgroup mountpoint does not align" |
| `compute.nodes` | `{}` | `cpu-workers`, `gpu-workers` | The chart ships no NodeSets; each key becomes a NodeSet named `<release>-<key>` |
| `compute.nodes.*.affinity` | (none) | `cloud.google.com/gke-nodepool` in `cpu-4` / `gpu` | Required: a NodeSet without node affinity is rejected. The chart does not read `nodeSelector` under `compute.nodes` |
| `slurmConfig.DefMemPerCPU` | `4096` | `100` (base), `2000` (GKE overlay) | Must fit within the node's available memory per CPU. See DefMemPerCPU formula below |
| `controller.stateVolume.storageClassName`, `login.sshKeyVolume.storageClassName`, `database.mysqlCluster.persistence.storageClassName` | (unset: cluster default StorageClass) | `premium-rwo` | SSD-backed GCE Persistent Disk. Change to `standard-rwo` for cost savings in non-production environments |
| `database.mysqlCluster.resources` / `persistence.size` | 16 CPU / 64Gi, `512Gi` | 100m / 256Mi (1Gi limit), `5Gi` | Operator defaults are sized for production; they do not fit on e2-standard-4 |
| `moco.enabled` (sunk chart) | `true` | `false` | MOCO is installed separately to avoid version conflicts |
| `operator.resources` (sunk chart) | 8 CPU / 32Gi | 250m / 256Mi | Chart defaults are sized for CoreWeave production nodes. They do not fit on e2-standard-4 |
| `controller.resources`, `login.common.pod.resources`, `syncer.resources`, `munge.resources` | 4 CPU / 16Gi, 4 CPU / 8Gi, 200m / 1Gi, 1 CPU / 2Gi | 250m / 512Mi, 250m / 512Mi, 100m / 128Mi, 100m / 128Mi | Same reason, per-cluster components in the slurm chart |

"Chart default" means the value in effect when the key is left unset. In SUNK 8.x that is usually an operator default rather than a value in the chart's `values.yaml`.

## Node Label Mapping

| CoreWeave label | GKE equivalent |
|-----------------|----------------|
| `node.coreweave.cloud/class: cpu` | `cloud.google.com/gke-nodepool: <cpu-pool>` |
| `node.coreweave.cloud/class: gpu` | `cloud.google.com/gke-nodepool: <gpu-pool>` |

## GPU Driver Workaround

GKE mounts NVIDIA drivers at `/usr/local/nvidia` after container startup, leaving the `ldconfig` cache stale. Without a fix, `slurmd` fails with `libnvidia-ml.so.1: cannot open shared object file`.

The workaround is an s6 oneshot script in the Slurm values that runs `ldconfig` at boot:

```yaml
compute:
  s6:
    nvidia-setup:
      type: oneshot
      # a script oneshot must set timeoutUp
      timeoutUp: 0
      timeoutDown: 0
      script: |
        #!/usr/bin/env bash
        if [ -d /usr/local/nvidia/lib64 ]; then
          echo /usr/local/nvidia/lib64 > /etc/ld.so.conf.d/nvidia.conf
          ldconfig
          ln -sf /usr/local/nvidia/bin/nvidia-smi /usr/local/bin/nvidia-smi 2>/dev/null || true
        fi
```

## DefMemPerCPU Formula

```
DefMemPerCPU = (node_allocatable_memory_MB - reservedMemory_MB) / cpus_available_to_slurm
```

| Machine type | Allocatable RAM | vCPUs | Recommended DefMemPerCPU |
|-------------|----------------|-------|--------------------------|
| e2-standard-4 | ~15,000 MB | 4 | 100 (conservative, for dev) |
| e2-standard-8 | ~30,000 MB | 8 | 3000-3800 |
| e2-standard-16 | ~62,000 MB | 16 | 3800-4000 |
| n2-standard-32+ | 125,000+ MB | 32+ | 4096 (the operator default is fine) |

## GKE-Specific Constraints

**GKE Standard only.** Autopilot is not supported. SUNK requires privileged pods, hostNetwork, custom DaemonSets, and fine-grained node pool control that Autopilot does not allow.

**NFS image compatibility.** Only `itsthenetwork/nfs-server-alpine:12` works on GKE's Container-Optimized OS nodes. Kernel-based NFS servers fail because COS does not load the NFS kernel module. The registry.k8s.io NFS image fails because its Docker manifest v1 format is rejected by containerd v2.1.

**System pod patches are not durable.** GKE can revert toleration patches during cluster upgrades. Monitor for broken `kubectl exec` or DNS after upgrades and re-run `infrastructure/patch-gke-tolerations.sh`.

**Syncer/scheduler startup delay.** After `helm install`, the `slurm-syncer`, `slurm-scheduler` and `slurm-hooksapi` pods show `CreateContainerConfigError` (`secret "slurm-syncer" not found`) for a few minutes. This is normal. The operator's `slurm-jwt-secret-job` pod must create the `slurm-syncer` Secret first. Do not delete or restart these pods during this window.

**GKE GPU driver path.** GKE mounts NVIDIA drivers at `/home/kubernetes/bin/nvidia` for DaemonSets like dcgm-exporter, and `/usr/local/nvidia` for compute pods. The ldconfig cache is stale at container startup. The s6 ldconfig workaround is mandatory.

**GCM port collision.** GKE runs its own Node Problem Detector on ports 20256/20257. The GCM health check port must be shifted (default: 20357) to avoid collisions.
