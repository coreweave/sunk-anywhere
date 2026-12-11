# Generic / Bare-Metal Adaptations

**Validation in progress on bare-metal and self-managed Kubernetes.**

These are the settings and considerations specific to bare-metal or self-managed Kubernetes clusters.

## NVIDIA Device Plugin

Install the standard NVIDIA device plugin manually:

```bash
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm install nvidia-device-plugin nvdp/nvidia-device-plugin --namespace kube-system
```

Or enable it via the SUNK chart:

```yaml
nvidia-device-plugin:
  enabled: true
```

## StorageClass

Use your cluster's default StorageClass or create one for your storage backend (Ceph, NFS-provisioner, local-path, etc.):

```yaml
controller:
  stateVolume:
    storageClassName: ceph-block

database:
  mysqlCluster:
    persistence:
      storageClassName: ceph-block

login:
  sshKeyVolume:
    storageClassName: ceph-block
```

## Lock Taint Patching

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

Common DaemonSets that need patching on bare-metal:

| DaemonSet | Typical namespace | Impact if evicted |
|-----------|-------------------|-------------------|
| Calico/Cilium CNI | kube-system | Pod networking breaks |
| kube-proxy | kube-system | Service routing breaks |
| CSI node drivers | kube-system | Volume attach/detach breaks |
| NVIDIA device plugin | kube-system | GPU resource advertising stops |

## InfiniBand

If your bare-metal nodes have InfiniBand, configure IB resources in your compute values:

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

## Topology Configuration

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

## Shared Filesystem

**Dev/test:** In-cluster NFS server.

**Production:**
- **External NFS server** for general-purpose shared storage.
- **Weka** for high-performance storage (mount via s6 bootstrap scripts or Weka CSI driver).
- **Lustre** for high-throughput parallel workloads (mount via s6 scripts or Lustre CSI driver).

### Weka

Mount via s6 bootstrap scripts:

```yaml
login:
  s6:
    mount-weka:
      type: oneshot
      # a script oneshot must set timeoutUp
      timeoutUp: 0
      timeoutDown: 0
      script: |
        #!/usr/bin/env bash
        mkdir -p /mnt/weka
        mount -t wekafs <weka-endpoint>/fs /mnt/weka

compute:
  # compute.s6 applies to every compute pod
  s6:
    mount-weka:
      type: oneshot
      timeoutUp: 0
      timeoutDown: 0
      script: |
        #!/usr/bin/env bash
        mkdir -p /mnt/weka
        mount -t wekafs <weka-endpoint>/fs /mnt/weka
```

Alternatively, use the Weka CSI driver with PersistentVolumeClaims.

When running the Weka client on compute nodes, reserve CPU cores so Slurm does not schedule jobs on them:

```yaml
slurmConfig:
  CPUSpecList: "0-3"  # Reserve cores 0-3 for system/Weka
```

### Lustre

**On-premises Lustre:** Mount via s6 scripts similar to the Weka example, using `mount -t lustre`.
