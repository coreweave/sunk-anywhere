# EKS storage — shared `/home` for SUNK

Two paths provide a `ReadWriteMany` `slurm-home` PVC in the `tenant-slurm` namespace.
Pick one. Both converge on the same PVC name.

Per [docs/eks/conventions.md](../../../docs/eks/conventions.md).

## Path 1 — managed EFS (production)

- Cost: roughly $30/mo for 100 GiB in bursting mode (storage only; throughput is free below the burst credit budget).
- Durable across AZs, maintained by AWS.

```bash
./setup-efs.sh --cluster sunk-eks --region us-east-1 --profile your-aws-profile
# Renders and applies efs-storageclass.yaml.template automatically.
sed "s/__EFS_FS_ID__/$(cat /tmp/sunk-efs-id)/g" efs-pv-home.yaml.template | kubectl apply -f -
```

`setup-efs.sh` is idempotent: re-running reuses the filesystem (via creation-token),
security group (by name+VPC), and mount targets (by subnet).

## Path 2 — NFS-server pod (budget / dev)

- Cost: $0 beyond the backing `gp3` EBS volume (~$8/mo for 100 GiB).
- Single point of failure (one pod on `cpu-control`). Do not use for prod.

```bash
kubectl apply -f nfs-server-pod-eks.yaml
```

This is the default for the sub-$50/day budget profile.

## How helm references it

The slurm chart has no dedicated home-volume key in 8.x; `/home` is an ordinary
volume on the login and compute pods, mounted at `/home` by
`helm-values/base/slurm-values.yaml`.

**Path 2 (NFS-server pod)** is what `helm-values/eks/slurm-values.yaml` ships. It
mounts the export directly by the Service ClusterIP, because the kubelet cannot
resolve cluster DNS names for NFS mounts:

```yaml
login:
  common:
    pod:
      volumes:
        - name: shared-home
          nfs:
            server: "10.100.97.110"
            path: /
compute:
  volumes:
    - name: shared-home
      nfs:
        server: "10.100.97.110"
        path: /
```

**Path 1 (EFS)** has no NFS Service, so point the same `shared-home` volume at the
`slurm-home` PVC instead. This variant has not been validated on 8.x:

```yaml
login:
  common:
    pod:
      volumes:
        - name: shared-home
          persistentVolumeClaim:
            claimName: slurm-home
compute:
  volumes:
    - name: shared-home
      persistentVolumeClaim:
        claimName: slurm-home
```

## Switching paths

Drain the existing PVC first. The PV is `Retain`, so the data remains on the
backing EBS (Path 2) or EFS (Path 1) until you delete the PV explicitly.
