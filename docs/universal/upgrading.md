# Upgrading SUNK

This page covers upgrading a running SUNK 8.x deployment to a newer 8.x release. Upgrade the `sunk` chart (operator and CRDs) first, then the `slurm` chart.

> **Coming from 7.x?** The 8.x charts use a different values layout, and the SUNK operator now builds the cluster from a `SlurmCluster` resource. The `helm-values/` files in this repo are already in the 8.x layout. This page does not cover the 7.x to 8.x migration: follow the SUNK 8.0 release notes at https://docs.coreweave.com/release-notes/sunk-8-0 first.

## What to Check After an Upgrade

1. **GPU configuration (gres.conf).** Outside CoreWeave, the post-upgrade script writes per-node GPU entries into `gres.conf` in the `slurm-slurm-conf` ConfigMap. In 8.x that ConfigMap is operator-managed and manual edits are reverted by the operator, so this step has not been verified on 8.x. Treat it as best effort and confirm with `sinfo` and a GPU job afterwards.
2. **Provider system tolerations may be reverted.** Provider control plane reconciliation may strip the lock taint toleration from system pods.

The post-upgrade script (`infrastructure/<provider>/sunk-post-upgrade.sh`) automates these fixups.

## Pre-Upgrade Checklist

```bash
# Verify health
kubectl get slurmcluster -n tenant-slurm   # READY column shows Ready
kubectl get pods -n tenant-slurm
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname

# Backup
kubectl get configmap slurm-slurm-conf -n tenant-slurm -o yaml > gres-backup.yaml
helm get values sunk -n sunk > sunk-values-backup.yaml
helm get values slurm -n tenant-slurm > slurm-values-backup.yaml

# Drain jobs
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- scontrol update PartitionName=ALL State=DRAIN
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- squeue  # wait for empty
```

## Upgrade

The charts are pulled from the `sunk.cwcr.io` OCI registry. The chart version is the SUNK version, and both charts are published at the same version.

```bash
SUNK_VERSION=8.3.0

# Log in to the chart registry (CoreWeave API access token as the password)
echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io --username [EMAIL] --password-stdin

# Operator first
helm upgrade sunk oci://sunk.cwcr.io/charts/sunk --version "$SUNK_VERSION" -n sunk \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/<provider>/sunk-values.yaml \
  --timeout=5m

# Then the Slurm chart
helm upgrade slurm oci://sunk.cwcr.io/charts/slurm --version "$SUNK_VERSION" -n tenant-slurm \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/<provider>/slurm-values.yaml \
  --timeout=5m

# Post-upgrade fixes (gres.conf, tolerations, pod restarts)
bash infrastructure/<provider>/sunk-post-upgrade.sh

# Re-enable partitions
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- scontrol update PartitionName=ALL State=UP
```

The `slurm` chart only updates the `SlurmCluster` and `NodeSet` resources; the SUNK operator then rolls the change out to the pods. `helm upgrade` returning does not mean the rollout has finished, so wait for the cluster to report `Ready` before verifying.

## Post-Upgrade Verification

```bash
kubectl get slurmcluster -n tenant-slurm                                       # READY column shows Ready
kubectl get pods -n tenant-slurm                                               # all Running
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo              # nodes idle
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname  # job works
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --gres=gpu:1 --mem=100 nvidia-smi  # GPU works
```

`kubectl get slurmcluster` shows per-component readiness (SLURMCTLD, SYNCER, SCHEDULER, LOGIN, NSSCACHE, DATABASE, ACCOUNTING, CLEANUPCOMPLETING, RESTD).

If `slurm-syncer`, `slurm-scheduler` or `slurm-hooksapi` show `CreateContainerConfigError` with `secret "slurm-syncer" not found`, the operator's JWT job (pod `slurm-jwt-secret-job-<id>`) has not finished yet. That is normal for a few minutes.

## Version Reference

| SUNK release (chart version) | Slurm version |
|---|---|
| 8.3.0 | 25.11.8-coreweave.2 |
| 8.2.0 | 25.11.8-coreweave.2 |
| 8.1.1 | 25.11.8-coreweave.1 |
| 8.1.0 | 25.11.8-coreweave.1 |
| 8.0.0 | 25.11.6-coreweave.2 |

The values files do not pin image tags: each chart release picks the Slurm version it pairs with. To see what is deployed:

```bash
helm list -n sunk
helm list -n tenant-slurm
helm show chart oci://sunk.cwcr.io/charts/slurm --version 8.3.0
```
