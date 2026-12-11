# Helm Values Reference

> **Note:** Provider-specific values (storage classes, node labels, node affinity, GPU driver paths) are documented in each provider's deployment guide and adaptations doc. This reference covers the universal settings.

This document annotates every setting in the base values files under `helm-values/base/` (plus the GCM values in the provider directories) and explains why each differs from the chart and operator defaults. Customization recipes at the end cover the most common changes.

It describes the SUNK 8.x chart layout. In 8.x the `slurm` chart renders one `SlurmCluster` resource plus one `NodeSet` per compute node group, and the SUNK operator builds everything else from them. Two consequences run through this whole reference:

- A value you leave unset takes the **operator default**, not a chart default.
- The Slurm cluster name is the Helm release name (`slurm` in the deployment guides), and resource names are derived from it (`slurm-controller`, `slurm-login-users`, `slurm-cpu-workers`).

## Files Overview

| File | Chart | Namespace | Purpose |
|------|-------|-----------|---------|
| `sunk-values.yaml` | `oci://sunk.cwcr.io/charts/sunk` | `sunk` | SUNK operator, CRDs, optional NVIDIA device plugin |
| `slurm-values.yaml` | `oci://sunk.cwcr.io/charts/slurm` | `tenant-slurm` | Slurm controller, accounting, database, login, compute, partitions, REST API, syncer, pod scheduler, nsscache |
| `gcm-values.yaml` | `oci://ghcr.io/facebookresearch/charts/gcm` | `tenant-slurm` | GPU health checks via GCM (GPU Cluster Monitoring) |

Each chart is installed with the base file plus a provider overlay: `-f helm-values/base/<file> -f helm-values/<provider>/<file>`. The `sunk` and `slurm` charts are published at the same version as the SUNK release (for example `8.3.0`).

Install order matters: `sunk` first, then `slurm`, then `gcm`. The SUNK operator must be running before the Slurm chart is installed, because the operator is what turns the `SlurmCluster` and `NodeSet` resources into pods.

---

## sunk-values.yaml (SUNK Operator)

In 8.x the `sunk` chart holds only cluster-wide pieces: the operator, its CRDs (`slurmclusters`, `nodesets`, `nodeslices`), the optional NVIDIA device plugin and the optional MOCO operator. The syncer and scheduler are per-cluster and are configured in the Slurm chart.

### imagePullSecrets

```yaml
imagePullSecrets:
  - name: sunk-registry
```

**Required for non-CoreWeave deployments.** The operator image is pulled from `sunk.cwcr.io`, which needs credentials. Create the `sunk-registry` secret in the operator namespace before installing (see your provider's deployment guide).

### nvidia-device-plugin

```yaml
nvidia-device-plugin:
  enabled: false
```

Most managed Kubernetes providers auto-install their own NVIDIA device plugin on GPU node pools. The chart-bundled plugin conflicts with it (duplicate `nvidia.com/gpu` resources). On bare-metal, you may want to enable this or install the plugin separately (the generic overlay sets `enabled: true`).

### operator

```yaml
operator:
  image:
    repository: sunk.cwcr.io/operator
```

**Required for non-CoreWeave deployments.** The chart default points at a CoreWeave-internal registry. The tag is left unset so it follows the chart version.

```yaml
  resources:
    requests:
      cpu: 250m
      memory: 256Mi
    limits:
      memory: 1Gi
```

Chart defaults (8 CPU / 32 Gi) are sized for CoreWeave production nodes. Adjust these to fit your node sizes.

```yaml
  tolerations:
    - key: sunk.coreweave.com/lock
      operator: Exists
      effect: NoExecute
```

The lock taint. Without this, the operator pod gets evicted when compute pods join a shared node. See [architecture.md](architecture.md#the-lock-taint) for the full explanation.

```yaml
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: <provider-node-pool-label>
                operator: In
                values:
                  - <cpu-pool-name>
```

Pins the operator to the CPU node pool. This block lives in the provider overlay, not the base file. It is needed because the chart default requires the node label `node.coreweave.cloud/class=cpu`, which only exists on CoreWeave. Update the label key and value to match your provider's node pool labeling convention.

There are no `podMonitor` or `vmPodScrape` toggles in the 8.x chart. The operator creates `VMPodScrape` objects itself when that CRD is installed in the cluster.

### moco

```yaml
moco:
  enabled: false
```

MOCO is installed as a standalone chart before SUNK. Disabling it here avoids duplicate MOCO installations with potential version conflicts.

---

## slurm-values.yaml (Slurm Chart)

This is the largest values file. It configures every Slurm daemon, compute nodes, partitions, networking, storage, and user provisioning.

### slurmCluster.spec

Cluster-wide settings that apply to every control plane component (controller, accounting, REST API, syncer, scheduler). There are no per-component `affinity`, `tolerations` or `priorityClassName` values in 8.x; these are the only knobs.

```yaml
slurmCluster:
  spec:
    affinity: null
```

**Required for non-CoreWeave deployments.** The chart default schedules the control plane only onto nodes labeled `node.coreweave.cloud/class=cpu`. The base file clears it, and each provider overlay sets one full affinity object for the whole control plane:

```yaml
slurmCluster:
  spec:
    affinity:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - key: <provider-node-pool-label>
                  operator: In
                  values:
                    - <cpu-pool-name>
```

Login pods do not inherit this affinity (see [login](#login)), and the MOCO MySQL pod placement is operator-managed.

```yaml
    tolerations:
      - key: sunk.coreweave.com/lock
        operator: Exists
        effect: NoExecute
```

One lock taint toleration list for the whole control plane. See [architecture.md](architecture.md#the-lock-taint).

```yaml
    sunkImage:
      repository: sunk.cwcr.io/operator
    imagePullSecrets:
      - name: sunk-registry
```

**Required for non-CoreWeave deployments.** The syncer and scheduler run the SUNK operator image, which defaults to a CoreWeave-internal registry. `imagePullSecrets` covers the control plane and the compute NodeSet pods; login pods do not use it. Create the `sunk-registry` secret in the Slurm namespace as well as the operator namespace.

Settings the base file leaves unset on purpose:

| Key | Default when unset |
|-----|--------------------|
| `slurmCluster.spec.slurmImage.{repository,tag}` | `ghcr.io/coreweave/slurm-containers/controller` (public) at the Slurm version this chart release pairs with, on Ubuntu 24.04. Set it only if you mirror the images |
| `slurmCluster.spec.priorityClassName` | `sunk-control-plane` |
| `slurmCluster.spec.protocolVersion` | Not set by the kit. 8.x accepts `25_05` and `25_11` |

The Slurm cluster name is not a value: it is the Helm release name.

### controller

```yaml
controller:
  resources:
    requests:
      cpu: 250m
      memory: 512Mi
    limits:
      memory: 1Gi
```

The Slurm controller daemon (`slurmctld`). Runs as the Deployment `slurm-controller` with containers `slurmctld`, `munged` and `watch`. The image is not pinned here; it comes from `slurmCluster.spec.slurmImage`.

The controller is the most resource-intensive control plane component. For clusters with more than a few hundred jobs in flight, increase the memory limit.

```yaml
  stateVolume:
    storageClassName: null
    size: 5Gi
```

Persistent volume for Slurm state (job queue, node state), created as the PVC `slurm-slurmctld-state`. The base leaves `storageClassName` unset so Kubernetes uses the cluster default StorageClass; provider overlays set it explicitly (`<provider-storage-class>`). If your cluster has no default StorageClass and you do not set one, the PVC stays Pending.

### rest

```yaml
rest:
  enabled: true
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      memory: 512Mi
```

The Slurm REST API (`slurmrestd`), deployed as the Deployment and Service `slurm-restd`. It is rendered only when `enabled` is explicitly `true`. Lower resource requirements because it proxies requests to `slurmctld`.

### accounting

```yaml
accounting:
  database:
    backend: moco
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      memory: 512Mi
```

The Slurm accounting daemon (`slurmdbd`), deployed as the Deployment `slurm-accounting`.

`accounting.database.backend` selects where accounting data lives. The accepted values are `moco`, `cwdb` and `external`. **Always write it out**: `cwdb` is a CoreWeave-only operator, and the kit sets `moco` explicitly so the backend never falls back to it. `moco` needs the MOCO operator, which the deployment guides install from its own chart. For `external`, see [Use an external MySQL database](#use-an-external-mysql-database).

### database.mysqlCluster

```yaml
database:
  mysqlCluster:
    resources:
      requests:
        cpu: 100m
        memory: 256Mi
      limits:
        memory: 1Gi
    persistence:
      size: 5Gi
```

The MOCO `MySQLCluster` for Slurm accounting, used when `accounting.database.backend` is `moco`. The operator creates a `MySQLCluster` named `slurm`, which MOCO turns into the StatefulSet `moco-slurm` (pod `moco-slurm-0`, Services `moco-slurm-primary` and `moco-slurm-replica`, PVC `mysql-data-moco-slurm-0`). Resource requests are reduced for smaller node sizes.

`persistence.storageClassName` is set in the provider overlays (`<provider-storage-class>`); when unset, Kubernetes uses the cluster default StorageClass. There is no affinity or node selector for the database pod: its placement is operator-managed.

### login

8.x creates login pods per POSIX group, not from a replica count.

```yaml
login:
  groups:
    - name: users
      groupPods: true
      userPods: false
```

Each entry in `login.groups` names a POSIX group:

- `groupPods` (default `true`) creates one shared StatefulSet for the group, named `<release>-login-<group>`.
- `userPods` (default `false`) creates one pod per member of the group. This needs nsscache.

The kit declares the single group `users` with a shared pod, which works with nsscache disabled (local users). That gives the StatefulSet and Service `slurm-login-users`, and the pod `slurm-login-users-0` (container `sshd`). With `login.groups` empty there are no login pods at all. If you enable nsscache, use a group name that exists in your directory.

```yaml
  sshKeyVolume:
    storageClassName: null
    size: 1Gi
    accessModes:
      - ReadWriteOnce
```

Persists SSH host keys (PVC `slurm-ssh-host-keys`) so the login node keeps the same fingerprint across restarts. The operator default access mode is `ReadWriteMany`; `ReadWriteOnce` is enough for a single shared login pod and works on block-storage classes. Provider overlays set `storageClassName`.

```yaml
  common:
    pod:
      resources:
        requests:
          cpu: 250m
          memory: 512Mi
        limits:
          memory: 2Gi
      tolerations:
        - key: sunk.coreweave.com/lock
          operator: Exists
          effect: NoExecute
```

Pod settings for every login pod live under `login.common.pod` (image, resources, env, volumes, volumeMounts, podSecurityContext, securityContext, affinity, tolerations). They can be overridden per kind under `login.groupPods` and `login.userPods`. The operator default is 4 CPU / 8Gi per login pod; the base reduces it for smaller nodes.

Login pods do **not** inherit `slurmCluster.spec.affinity` or its tolerations, so the lock taint toleration is repeated here and each provider overlay sets `login.common.pod.affinity` to its CPU node label.

```yaml
      volumes:
        - name: shared-home
          nfs:
            server: nfs-server.tenant-slurm.svc.cluster.local
            path: /
      volumeMounts:
        - name: shared-home
          mountPath: /home
```

Mounts the in-cluster NFS server as `/home` on the login pods. There is no global volume list in 8.x: the same volume is declared again under [compute](#compute) so that login and compute pods see the same `/home`. All user data, job scripts, and output land here.

```yaml
    service:
      type: ClusterIP
```

Service settings live under `login.common.service` (type, externalTrafficPolicy, loadBalancerClass, loadBalancerSourceRanges, annotations, labels, additionalPorts). The operator default is `LoadBalancer` with `externalTrafficPolicy: Local`. The base sets `ClusterIP`, with `kubectl port-forward` as the safe default:

```bash
kubectl port-forward -n tenant-slurm svc/slurm-login-users 2222:22
```

To expose login externally, see [Expose login via LoadBalancer](#expose-login-via-loadbalancer) and your provider's adaptations doc for load balancer annotations.

### compute

The compute section configures Slurm worker nodes. Each entry under `compute.nodes` becomes a NodeSet named `<release>-<key>`. Partitions are declared separately (see [partitions](#partitions)).

#### Top-level compute settings

```yaml
compute:
  reservedMemory: "0"
```

Memory reserved from Slurm's perspective. The default is `4Gi`. On small nodes, subtracting 4 Gi makes `DefMemPerCPU` go negative, causing every job to be rejected with "Requested node configuration is not available."

```yaml
  cacheDropper:
    enabled: false
```

The cache-dropper sidecar periodically drops OS page caches to improve job isolation. Not needed for development environments. `compute.cacheDropper.enabled` is the only cache-dropper key; there is no top-level toggle.

```yaml
  volumes:
    - name: shared-home
      nfs:
        server: nfs-server.tenant-slurm.svc.cluster.local
        path: /
  volumeMounts:
    - name: shared-home
      mountPath: /home
```

The same NFS `/home` volume the login pods mount, applied to every compute NodeSet.

```yaml
  pyxis:
    enabled: true
```

Pyxis/Enroot enables running containers inside Slurm jobs (`srun --container-image=...`). It is on by default in 8.x. When it is enabled and the profiles are left unset, the operator applies the `localhost/enroot` AppArmor profile and the `profiles/enroot` seccomp profile, which managed Kubernetes nodes do not ship. Provider overlays pick one of two paths:

1. **Seccomp DaemonSet path** (the base default): apply `infrastructure/universal/seccomp-installer-daemonset.yaml` before installing the Slurm chart. On nodes without the `enroot` AppArmor profile (GKE COS) also set `pyxis.appArmorProfile: unconfined`.
2. **Privileged-supersedes path** (EKS): set both profiles to unconfined.

An empty string or `null` does **not** clear the profiles in 8.x; the operator falls back to its defaults. Set them explicitly:

```yaml
compute:
  pyxis:
    enabled: true
    appArmorProfile: unconfined
    podSecurityContext:
      seccompProfile:
        type: Unconfined
```

See [security-model.md](security-model.md) for the full security model.

```yaml
  securityContext:
    privileged: true
```

Required for cgroup management on most managed Kubernetes providers. Without this, `slurmd` fails with "cgroup mountpoint does not align with cgroup root" because the cgroup hierarchy differs from what the container expects.

```yaml
  topologyLabels:
    tree:
      - topology.kubernetes.io/zone
      - topology.example.com/rack
    block: topology.example.com/nvlink-domain
```

Requires SUNK 8.4.0 or later; not set in the base or any overlay. The operator generates `topology.yaml` from Node labels (`compute.generateTopology`, default `true`) and, when `topologyLabels` is unset, reads only the CoreWeave topology labels, which nodes on other providers do not carry. `tree` lists the label keys of one to three switch levels, top level first; `block` is the single label key whose value names a node's block. See [Topology Configuration](../generic/generic-adaptations.md#topology-configuration) for naming rules, reload behaviour and the bring-your-own `topology.yaml` route.

#### GPU driver workaround (s6 oneshot)

This block is not in the base file; the GKE overlay ships it.

```yaml
  s6:
    nvidia-setup:
      type: oneshot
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

Some providers mount NVIDIA drivers after container startup, leaving the `ldconfig` cache stale. Without this script, `slurmd` fails with `libnvidia-ml.so.1: cannot open shared object file` and GPU jobs fail because `nvidia-smi` is not on `PATH`. Adjust the path (`/usr/local/nvidia`) if your provider mounts drivers elsewhere.

The script runs once at container boot via the s6 init system, before `slurmd` starts.

8.x validates s6 entries: a `script` oneshot must set `timeoutUp`, longruns need a timeout, an entry sets exactly one of `script` or `packages`, and service ordering uses `depends:`.

#### Node groups

```yaml
  nodes:
    cpu-workers:
      enabled: true
      replicas: 2
      resources:
        requests:
          cpu: 250m
          memory: 256Mi
        limits:
          memory: 512Mi
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: kubernetes.io/os
                    operator: In
                    values:
                      - linux
      tolerations: []
```

CPU compute nodes, rendered as the NodeSet `slurm-cpu-workers`. Things to know:

- **`affinity` is required.** A NodeSet without a node affinity is rejected ("either nodeSelector or nodeAffinity must be set"). The base term matches every Linux node; provider overlays replace `nodeSelectorTerms` with the CPU node pool label. The chart does not read `nodeSelector` under `compute.nodes`.
- The image is not pinned. It defaults to `ghcr.io/coreweave/slurm-containers/controller-extras` at the chart's Slurm version.
- Do not add a `definitions:` list outside CoreWeave. Any NodeSet that names a definition is merged onto the chart's `base` definition, which requires the node label `node.coreweave.cloud/state=production` and leaves the pods Pending.

Each replica becomes a Slurm node, with pod names like `slurm-cpu-workers-000-015` (containers `slurmd` and `munged`). The node's resources are constrained by the container limits, not the underlying VM.

```yaml
    gpu-workers:
      enabled: true
      replicas: 1
      gresGpu: ""
      resources:
        requests:
          cpu: 250m
          memory: 256Mi
          nvidia.com/gpu: "1"
        limits:
          memory: 512Mi
          nvidia.com/gpu: "1"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: kubernetes.io/os
                    operator: In
                    values:
                      - linux
      tolerations:
        - key: nvidia.com/gpu
          operator: Exists
          effect: NoSchedule
```

GPU compute nodes, rendered as the NodeSet `slurm-gpu-workers`. Key differences from CPU nodes:

- `gresGpu` is empty in the base and set by the provider overlay. For example `gresGpu: "l4:1"` registers one L4 GPU as a Slurm GRES resource. Change the type and count to match your hardware (e.g., `h100:8`).
- `nvidia.com/gpu: "1"` in resource requests/limits ensures the Kubernetes scheduler places the pod on a GPU node and assigns it one GPU.
- GPU NodeSets get the CUDA variant of the extras image, selected by `compute.cudaVersion` (operator default `13.0`).
- The `nvidia.com/gpu` toleration allows scheduling onto GPU nodes that carry this taint by default.
- Provider overlays replace the affinity term with the GPU node pool label.
- Where the provider mounts drivers at a non-standard path, the overlay adds `LD_LIBRARY_PATH` and `PATH` env vars (the GKE overlay does) to supplement the s6 oneshot script by making NVIDIA tools available to user jobs.

### partitions

```yaml
partitions:
  auto:
    enabled: false
  cpu-workers:
    enabled: true
    feature: cpu-workers
  gpu-workers:
    enabled: true
    feature: gpu-workers
```

Partitions are a top-level section in 8.x, separate from the node groups.

- An `all` partition (the default, containing every node) always exists.
- `partitions.auto.enabled` (operator default: enabled) creates one partition per NodeSet, named `<release>-<nodeset>` (for example `slurm-cpu-workers`).
- The kit turns `auto` off and declares `cpu-workers` and `gpu-workers` itself, so partition names do not depend on the release name.

Each named partition takes `enabled`, `feature`, `config` and `default`. `feature` selects the nodes: every NodeSet carries its own key as a feature. Slurm partition options go under `config`, for example in a provider overlay:

```yaml
partitions:
  cpu-workers:
    config:
      OverSubscribe: "FORCE:2"
```

### scheduler (pod scheduler)

```yaml
scheduler:
  enabled: true
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      memory: 512Mi
  scope:
    type: namespace
    namespaces: []
  config:
    slurm:
      poolSize: 5
      usePersistentConnection: true
    scheduler:
      name: sunk
      gpuTypes:
        NVIDIA_L4: l4
      pollInterval: 10s
      terminationOffset: 5s
```

The SUNK pod scheduler lets native Kubernetes pods be scheduled through Slurm. It runs as the Deployment `slurm-scheduler` in the Slurm namespace and is placed by `slurmCluster.spec.affinity` and `slurmCluster.spec.tolerations`.

- `scope.type: namespace` limits it to pods in specific namespaces. The 8.x default is `cluster`, so the base sets it explicitly. Empty `namespaces` list means the scheduler watches the release namespace only.
- `config.scheduler.name` is the name pods opt in with (`schedulerName: sunk` on the pod spec). When unset it defaults to `<release>-scheduler`.
- `config.scheduler.gpuTypes` maps Kubernetes GPU resource names to Slurm GRES types. Add entries for each GPU type in your cluster.

### syncer

```yaml
syncer:
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      memory: 512Mi
```

Bidirectional state sync between Slurm and Kubernetes. Reports Slurm node/job state as Kubernetes CRD status fields. It runs as the Deployment `slurm-syncer` in the Slurm namespace and is always deployed in 8.x (there is no `enabled` flag).

The Secret `slurm-syncer` is created by a JWT job the operator runs itself (pod `slurm-jwt-secret-job-<id>`). Until it finishes, `slurm-syncer`, `slurm-scheduler` and `slurm-hooksapi` show `CreateContainerConfigError` (`secret "slurm-syncer" not found`). That is normal for the first few minutes of an install.

See [monitoring-guide.md](monitoring-guide.md) for metrics.

### nsscache

```yaml
nsscache:
  enabled: false
  existingSecret: nsscache-ldap-credentials
  fetchInterval: 60
  sudoGroups:
    - slurm-admins
```

Directory-backed user provisioning. **Disabled in the base**: the kit provisions local users (see [user-provisioning.md](user-provisioning.md)). nsscache defaults to enabled in 8.x, so the explicit `enabled: false` matters. The remaining values are a ready-to-use LDAP configuration for when you turn it on.

When enabled, the operator runs nsscache as the Deployment `slurm-nsscache`, pulling POSIX users/groups from the directory every `fetchInterval` seconds, and generates `nsswitch.conf` itself. nsscache is the only source of directory users in 8.x (SCIM by default, or LDAP via `nsscacheConfig` with `source: ldap`); there is no SSSD integration.

- `existingSecret` references a pre-created Kubernetes Secret in the Slurm namespace with the LDAP bind password (key `nsscache-ldap-password`).
- `sudoGroups` lists directory groups whose members get password-less `sudo` on all Slurm pods.

```yaml
  nsscacheConfig:
    default:
      source: ldap
      cache: files
      maps: "passwd,shadow,group"
      timestamp_dir: /var/lib/nsscache
      ldap_uri: "ldap://openldap.tenant-slurm.svc.cluster.local:389"
      ldap_base: "dc=sunk,dc=local"
      ldap_bind_dn: "cn=readonly,dc=sunk,dc=local"
      ldap_rfc2307bis: "0"
      ldap_default_shell: "/bin/bash"
      ldap_scope: sub
      files_dir: /etc/nsscache
      files_cache_filename_suffix: cache
    passwd:
      ldap_filter: "(objectClass=posixAccount)"
    group:
      ldap_filter: "(objectClass=posixGroup)"
    shadow:
      ldap_filter: "(objectClass=shadowAccount)"
```

Points at the in-cluster OpenLDAP instance deployed via `infrastructure/universal/openldap.yaml`. Key settings:

- **Every value must be a string.** Quote numbers (`ldap_rfc2307bis: "0"`) and join lists with commas (`maps: "passwd,shadow,group"`).
- `cache: files` and `files_dir: /etc/nsscache` write cached passwd/group/shadow data to flat files.
- `maps` controls which POSIX databases are synced. `passwd`, `group`, and `shadow` cover user accounts, groups, and password aging.
- `ldap_rfc2307bis: "0"` uses classic RFC 2307 schema (not bis). Set to `"1"` if your LDAP uses `groupOfUniqueNames` instead of `posixGroup` with `memberUid`.
- `ldap_scope: sub` searches the entire subtree under `ldap_base`.
- Per-map `ldap_filter` sections narrow the LDAP query for each database.

If using a different identity provider, update the `ldap_*` fields.

### munge

```yaml
munge:
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      memory: 256Mi
```

Munge runs as a sidecar (`munged`) in the Slurm pods, providing shared-secret authentication between daemons. Reduced resources for smaller nodes.

### slurmConfig

```yaml
slurmConfig:
  DefMemPerCPU: 100
```

`slurmConfig` entries pass through to `slurm.conf`. `DefMemPerCPU: 100` replaces the default of 4096 MB, which does not fit on small nodes. See your provider's deployment guide for the DefMemPerCPU formula and recommended values by machine type.

`cgroup.conf` entries go under `slurmConfig.cgroupConfig`. `CgroupPlugin` defaults to `cgroup/v2` in 8.x.

The generated ConfigMaps (`slurm-slurm-conf`, `slurm-cgroup-conf`, `slurm-sshd-conf` and the rest) are operator-managed: a manual edit is reverted by the operator. Change the values and run `helm upgrade` instead.

---

## gcm-values.yaml (GPU Cluster Monitoring)

GCM provides GPU health checks that validate GPU functionality beyond what `nvidia-smi` reports. The values file lives in the provider directories (`helm-values/gke/gcm-values.yaml`, `helm-values/eks/gcm-values.yaml`); the GKE version is shown here.

```yaml
healthChecks:
  enabled: true
  cluster: slurm
  gpuCount: 1
```

- `cluster` must match the Slurm cluster name, which in 8.x is the Helm release name of the Slurm chart (`slurm` in the deployment guides). Labels health check metrics with this cluster name.
- `gpuCount` is the number of GPUs per node in the GPU pool. Set to match the GPU count in your `gresGpu` value.

```yaml
  prometheus:
    port: 20357
```

Some providers run their own Node Problem Detector on default ports. This shifts the GCM port to avoid collisions.

```yaml
  tolerations:
    - key: nvidia.com/gpu
      operator: Exists
    - key: sunk.coreweave.com/lock
      operator: Equal
      value: "true"
      effect: NoExecute
```

Two tolerations: one for GPU node taints, one for the SUNK lock taint. Both are needed because GCM runs as a DaemonSet on GPU nodes.

```yaml
monitoring:
  enabled: false
```

Disables the k8s exporter sidecar (which uses `--port=0`) to avoid port conflicts with provider Node Problem Detectors.

### Post-install patch

Some providers require a post-install patch to mount NVIDIA libraries at non-standard paths. See your provider's adaptations doc for details.

---

## Customization Recipes

### Change the cluster name

The Slurm cluster name is the Helm release name of the Slurm chart, so it is chosen at install time and every resource name follows it (`<release>-controller`, `<release>-login-users`, and so on). Keep the GCM value in step with it:

```bash
helm upgrade --install production-slurm oci://sunk.cwcr.io/charts/slurm --version 8.3.0 -n tenant-slurm \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/<provider>/slurm-values.yaml
```

```yaml
# gcm-values.yaml
healthChecks:
  cluster: production-slurm
```

The commands and resource names in this repo's docs and scripts assume the release name `slurm`.

### Scale compute nodes

Change `replicas` under the node group. Each replica is one Slurm node.

```yaml
# slurm-values.yaml
compute:
  nodes:
    cpu-workers:
      replicas: 10    # was 2
    gpu-workers:
      replicas: 4     # was 1
```

When scaling GPU workers, ensure your cluster has enough GPU nodes and your cloud account has sufficient GPU quota.

### Use a different GPU type

Three changes needed:

```yaml
# slurm-values.yaml
compute:
  nodes:
    gpu-workers:
      gresGpu: "h100:8"              # was "l4:1"
      resources:
        requests:
          nvidia.com/gpu: "8"        # was "1"
        limits:
          nvidia.com/gpu: "8"        # was "1"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: <provider-node-pool-label>
                    operator: In
                    values:
                      - <gpu-pool-name>

# Also update the pod scheduler GPU type map:
scheduler:
  config:
    scheduler:
      gpuTypes:
        NVIDIA_H100: h100            # was NVIDIA_L4: l4

# gcm-values.yaml
healthChecks:
  gpuCount: 8                        # was 1
```

### Use a managed NFS service

For production, replace the in-cluster NFS with a managed service.

1. Create the managed NFS instance in the same VPC/region as your Kubernetes cluster.
2. Update the `shared-home` volume in both places it is declared in slurm-values.yaml, `login.common.pod.volumes` and `compute.volumes`:

```yaml
login:
  common:
    pod:
      volumes:
        - name: shared-home
          nfs:
            server: <NFS_IP_OR_HOSTNAME>
            path: <SHARE_PATH>
compute:
  volumes:
    - name: shared-home
      nfs:
        server: <NFS_IP_OR_HOSTNAME>
        path: <SHARE_PATH>
```

   Helm replaces lists, so each `volumes` list in an overlay must be complete. The `volumeMounts` (`/home`) in the base file stay as they are.

3. Skip deploying `infrastructure/universal/nfs-server.yaml`.

If your shared storage is a PersistentVolumeClaim, the top-level `storage:` list is an alternative: each entry (`name`, `create`, `size`, `storageClassName`, `accessModes`, `mountPath`) is a PVC that the chart mounts into both login and compute pods.

### Expose login via LoadBalancer

```yaml
# slurm-values.yaml
login:
  common:
    service:
      type: LoadBalancer
      externalTrafficPolicy: Local
```

Add provider-specific load balancer annotations under `login.common.service.annotations` as needed. See your provider's adaptations doc.

After install, get the external IP:

```bash
kubectl get svc -n tenant-slurm slurm-login-users -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
```

Then SSH in:

```bash
ssh -p 22 <username>@<EXTERNAL_IP>
```

### Add login pods

There is no login replica count in 8.x. Login pods follow `login.groups`: add an entry for another shared pod, or set `userPods: true` to give each member of a group their own pod (this needs nsscache).

```yaml
# slurm-values.yaml
login:
  groups:
    - name: users
      groupPods: true
      userPods: false
    - name: <another-group>
      groupPods: true
      userPods: false
```

Each group gets its own StatefulSet and Service named `slurm-login-<group>`. All login pods share the same `/home` via NFS. The SSH host key volume is shared by every login pod, so with more than one login pod set `login.sshKeyVolume.accessModes` to `ReadWriteMany` on a StorageClass that supports it.

### Set production-appropriate DefMemPerCPU

Calculate based on your node type:

```
DefMemPerCPU = (allocatable_memory_MB - reservedMemory_MB) / cpus
```

Example for a node with 128 Gi allocatable memory and 32 vCPUs:

```yaml
# slurm-values.yaml
compute:
  reservedMemory: "4Gi"        # restore the default for production
slurmConfig:
  DefMemPerCPU: 3800           # (128000 - 4096) / 32 = 3872, round down
```

### Add a new node group (partition)

Add a new entry under `compute.nodes`, and a matching entry under `partitions` (the kit disables `partitions.auto`, so without it the new nodes are only in the `all` partition):

```yaml
# slurm-values.yaml
compute:
  nodes:
    cpu-workers:
      # ... existing ...
    gpu-workers:
      # ... existing ...
    highmem-workers:
      enabled: true
      replicas: 2
      resources:
        requests:
          cpu: 250m
          memory: 256Mi
        limits:
          memory: 1Gi
      tolerations: []
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: <provider-node-pool-label>
                    operator: In
                    values:
                      - <highmem-pool-name>

partitions:
  highmem-workers:
    enabled: true
    feature: highmem-workers
```

Then create the matching node pool in your provider.

### Enable directory user provisioning (nsscache/LDAP)

nsscache is disabled in the base values, and users are added locally (see [user-provisioning.md](user-provisioning.md)). To sync users from LDAP instead:

1. Deploy an LDAP server or point at your directory (`infrastructure/universal/openldap.yaml` is a starter).
2. Create a Secret with key `nsscache-ldap-password` in the Slurm namespace, named to match `nsscache.existingSecret`.
3. Enable nsscache and update the `ldap_uri`, `ldap_base` and `ldap_bind_dn` values:

```yaml
# slurm-values.yaml
nsscache:
  enabled: true
  nsscacheConfig:
    default:
      ldap_uri: "ldap://<LDAP_HOST>:389"
      ldap_base: "<BASE_DN>"
      ldap_bind_dn: "<BIND_DN>"
```

Make sure every name in `login.groups` is a group that exists in your directory.

### Use an external MySQL database

Replace MOCO with an external MySQL (e.g., managed cloud MySQL):

```yaml
# slurm-values.yaml
accounting:
  database:
    backend: external
    storageHost: <MYSQL_HOST>
    storageUser: <MYSQL_USER>
    storageLoc: <DATABASE_NAME>
    existingSecret: <SECRET_NAME>
```

`existingSecret` names a Kubernetes Secret in the Slurm namespace that holds the database password. The `database.mysqlCluster` values are not used with this backend. Refer to the Slurm chart's `values.yaml` for the full description of each field.

### Enable monitoring

The 8.x charts have no `podMonitor` or `vmPodScrape` values to turn on. The operator creates `VMPodScrape` objects itself when the VictoriaMetrics Operator CRD is installed in the cluster. For scrape configuration with Prometheus Operator or a managed Prometheus, see [monitoring-guide.md](monitoring-guide.md).
