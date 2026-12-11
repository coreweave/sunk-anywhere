---
name: upgrade-sunk
description: >
  Upgrade SUNK 8.x (Slurm on Kubernetes) via Helm on any provider. Covers pre-upgrade
  backup, helm upgrade execution (sunk chart first, then slurm chart, from the
  sunk.cwcr.io OCI registry), and the post-upgrade steps: gres.conf re-patch,
  system toleration re-patch, GPU pod restart, and Slurm node resume.
  Use when asked to "upgrade SUNK", "helm upgrade slurm", "update SUNK chart version",
  "upgrade Slurm", or "run post-upgrade steps after helm upgrade".
  The post-upgrade script automates steps 3-6 into a single command.
---

# Upgrade SUNK

Upgrade a running SUNK 8.x deployment via Helm. This skill covers the full upgrade lifecycle: pre-upgrade checks, the helm upgrade itself (the `sunk` chart first, then the `slurm` chart), and the post-upgrade fixups.

## SUNK Releases

In 8.x the chart version is the SUNK version: the `sunk` and `slurm` charts are published together under the same version. Each release pairs with one Slurm version, and the chart picks the matching images, so the values files do not pin image tags.

| SUNK release (chart version) | Slurm version |
|---|---|
| 8.3.0 | 25.11.8-coreweave.2 |
| 8.2.0 | 25.11.8-coreweave.2 |
| 8.1.1 | 25.11.8-coreweave.1 |
| 8.1.0 | 25.11.8-coreweave.1 |
| 8.0.0 | 25.11.6-coreweave.2 |

The commands below use a `SUNK_VERSION` variable. Set it to the release you are upgrading to:

```bash
export SUNK_VERSION=8.3.0
```

### Coming from 7.x

The 8.x charts use a different values layout and the SUNK operator now builds the cluster from a `SlurmCluster` resource. The `helm-values/` files in this kit are already in the 8.x layout. This skill does not cover the 7.x to 8.x migration: follow the SUNK 8.0 release notes at https://docs.coreweave.com/release-notes/sunk-8-0 before using the steps below.

## Why This Skill Exists

Two things need attention on a Helm upgrade:

1. **gres.conf may need to be re-patched.** Outside CoreWeave, the kit's post-upgrade script writes per-node GPU entries into `gres.conf` in the `slurm-slurm-conf` ConfigMap. In 8.x that ConfigMap is operator-managed and the operator reverts manual edits, so this step has NOT been verified on 8.x. Treat it as best effort and check `sinfo` and a GPU job afterwards (see Post-Upgrade Verification).

2. **System tolerations may be reverted.** Cloud providers periodically reconcile managed Deployment specs. A cluster upgrade or control plane update can strip the `sunk.coreweave.com/lock` toleration from system pods, causing critical components to be evicted. See your provider's toleration patching skill for details.

## Pre-Upgrade Checklist

Run these checks before upgrading. Upgrading a broken cluster makes diagnosis harder.

### 1. Verify current cluster health

```bash
# SlurmCluster reports Ready, all pods healthy
kubectl get slurmcluster -n tenant-slurm
kubectl get pods -n tenant-slurm
kubectl get pods -n sunk

# Slurm nodes idle
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo

# Quick job test
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname
```

If any nodes are in `down` or `drain` state, fix them before upgrading. Upgrading will not fix node registration issues.

### 2. Backup current gres.conf

```bash
kubectl get configmap slurm-slurm-conf -n tenant-slurm -o yaml > gres-backup.yaml
```

This backup lets you restore the exact gres.conf if the post-upgrade script's auto-detection picks wrong values.

### 3. Backup current Helm values

```bash
helm get values slurm -n tenant-slurm > slurm-values-backup.yaml
```

### 4. Check what will change

```bash
# Diff the new chart version against current
helm diff upgrade slurm oci://sunk.cwcr.io/charts/slurm --version "$SUNK_VERSION" \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/<provider>/slurm-values.yaml \
  -n tenant-slurm
```

This needs the registry login from Upgrade Procedure Step 1.

If `helm diff` is not installed: `helm plugin install https://github.com/databus23/helm-diff`

The slurm chart renders only the `SlurmCluster` resource and the compute `NodeSet` resources, so the diff shows changes to those; the operator applies the resulting ConfigMap and pod changes after the upgrade. Replace `<provider>` with your provider directory (e.g., `gke`, `eks`, `generic`).

### 5. Drain running jobs (if applicable)

```bash
# Set all partitions to drain (finish running jobs, reject new ones)
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- \
  scontrol update PartitionName=ALL State=DRAIN Reason="helm upgrade"

# Wait for running jobs to complete
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- squeue
```

For dev/test clusters with no running jobs, skip this step.

## Upgrade Procedure

### Step 1: Log in to the chart registry

The charts are OCI artifacts in `sunk.cwcr.io`. The password is a CoreWeave API access token and the username is the email that token belongs to:

```bash
echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io --username [EMAIL] --password-stdin
```

The `sunk-registry` image pull secret created at install time must still exist in both the operator namespace and the Slurm namespace.

### Step 2: Run helm upgrade

Upgrade the `sunk` chart (operator and CRDs) first:

```bash
helm upgrade sunk oci://sunk.cwcr.io/charts/sunk --version "$SUNK_VERSION" \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/<provider>/sunk-values.yaml \
  -n sunk

kubectl rollout status -n sunk deployment/sunk-controller-manager
```

Then the `slurm` chart, at the same version:

```bash
helm upgrade slurm oci://sunk.cwcr.io/charts/slurm --version "$SUNK_VERSION" \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/<provider>/slurm-values.yaml \
  -n tenant-slurm

# The operator rolls the change out. Re-run until the READY column shows Ready
kubectl get slurmcluster -n tenant-slurm
```

The base values clear the CoreWeave-specific node affinity (`slurmCluster.spec.affinity: null`) and the provider overlay sets your node label, so no `--set-json` override is needed. Replace `<provider>` with your provider directory.

### Step 3: Run the post-upgrade script

Run the post-upgrade script from your provider's infrastructure directory:

```bash
bash infrastructure/<provider>/sunk-post-upgrade.sh
```

> **Not verified on 8.x:** the gres.conf patch in this script edits the operator-managed `slurm-slurm-conf` ConfigMap, and the operator is expected to revert manual edits. Run the script, then confirm the result with the checks in Post-Upgrade Verification. If GPU nodes do not come back, do not keep re-patching: collect a dump with the `sunk-core-dump` skill.

This single script handles:
- Re-patching gres.conf with per-node GPU entries
- Re-patching system pod tolerations (provider-specific)
- Rolling-restarting GPU worker pods
- Resuming GPU nodes in Slurm
- Running verification checks

For CPU-only clusters (no GPU workers):

```bash
bash infrastructure/<provider>/sunk-post-upgrade.sh --skip-gres
```

To skip toleration patching (e.g., if you just ran it separately):

```bash
bash infrastructure/<provider>/sunk-post-upgrade.sh --skip-tolerations
```

### Step 4: Restore partitions

If you drained partitions in pre-upgrade step 5:

```bash
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- \
  scontrol update PartitionName=ALL State=UP
```

## Post-Upgrade Verification

The post-upgrade script runs basic checks automatically. For thorough verification:

```bash
# 1. SlurmCluster Ready, all pods healthy (no CrashLoopBackOff, Pending, or Error)
kubectl get slurmcluster -n tenant-slurm
kubectl get pods -n tenant-slurm
kubectl get pods -n sunk

# 2. All Slurm nodes idle (not down, drain, or INVALID_REG)
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- sinfo

# 3. CPU job works
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- srun --mem=100 hostname

# 4. GPU job works (if GPU workers are configured)
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- \
  srun --partition=gpu-workers --gres=gpu:1 --mem=100 nvidia-smi

# 5. Shared filesystem works
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- \
  bash -c 'echo upgrade-test > /home/v.txt && srun --mem=100 cat /home/v.txt && rm /home/v.txt'

# 6. kubectl exec works (system agents healthy)
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- echo "exec works"

# 7. DNS works inside pods
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- nslookup kubernetes.default
```

## What the Post-Upgrade Script Does

For reference, here is what the post-upgrade script automates.

### Step A: Re-patch gres.conf

Discovers GPU worker pods, determines their GPU type and count, and patches the `slurm-slurm-conf` ConfigMap with per-node GRES entries. (Not verified on 8.x: the ConfigMap is operator-managed, see the note in Step 3.) The `NodeName` qualifier is critical because without it, the `File=/dev/nvidia0` line applies to ALL nodes, crashing CPU workers.

### Step B: Re-patch system tolerations

Delegates to your provider's toleration patching script (e.g., `infrastructure/gke/patch-gke-tolerations.sh`), which adds the `sunk.coreweave.com/lock` NoExecute toleration to provider-managed system pods.

### Step C: Restart GPU worker pods

Deletes GPU worker pods so they restart with the updated gres.conf. The SUNK operator recreates them automatically.

### Step D: Resume nodes in Slurm

After pods restart, their Slurm nodes may be in `down` state. For each GPU
worker, the script polls `scontrol show node <pod>` until slurmd reports
`Gres=gpu:<type>:<N>` with a non-zero count, then runs
`scontrol update NodeName=<pod> State=RESUME`. This avoids the
"gres/gpu count reported lower than configured" race where the node
re-drains because we resumed before slurmd finished re-reading gres.conf.
If slurmd does not report GRES within the per-pod timeout (120s on the GKE
script), the resume is skipped and a warning is printed so the operator can
investigate.

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| GPU nodes stuck in `INVALID_REG` after upgrade | gres.conf not re-patched, patch has wrong GPU type, or the operator reverted the patch (not verified on 8.x) | Re-run the post-upgrade script. Check gres-backup.yaml for correct values and compare with the live `slurm-slurm-conf` ConfigMap. |
| `kubectl exec` fails with "No agent available" | System agent evicted after provider reconciliation | Re-run your provider's toleration patch script from `infrastructure/<provider>/` |
| GPU pod stuck `Pending` after restart | GPU node pool scaled down or quota hit | Check your provider's node pool or node group status |
| `scontrol update State=RESUME` fails | Node not yet registered after pod restart | Wait 30s and retry. Check slurmd logs: `kubectl logs -n tenant-slurm <gpu-pod> -c slurmd` |
| `helm upgrade` fails to pull the chart with an authentication error | Not logged in to `sunk.cwcr.io`, or the API access token expired | Re-run `helm registry login sunk.cwcr.io` (Step 1) |
| Pods `ImagePullBackOff` on `sunk.cwcr.io/operator` | `sunk-registry` pull secret missing or stale in that namespace | Recreate the `sunk-registry` secret in the operator namespace and the Slurm namespace |
| Post-upgrade script detects wrong GPU type | Label `sunk.coreweave.com/gres-gpu` missing, fallback heuristic wrong | Set `compute.nodes.<group>.gresGpu` (e.g. `"l4:1"`) in your provider values so the chart adds the correct label, or edit gres.conf manually using values from gres-backup.yaml and restart GPU pods |
| GPU node re-drains immediately after resume with `gres/gpu count reported lower than configured` | Resumed before slurmd finished re-reading gres.conf | The current GKE post-upgrade script waits for `Gres=gpu:<type>:N` before resuming. If you resumed manually, wait until `scontrol show node <pod>` shows the expected non-zero Gres line, then re-run `scontrol update NodeName=<pod> State=RESUME` |
| `slurm-syncer`, `slurm-scheduler`, `slurm-hooksapi` in `CreateContainerConfigError` (`secret "slurm-syncer" not found`) | The JWT job has not created the `slurm-syncer` Secret yet (normal for a few minutes) | Wait for the `slurm-jwt-secret-job-<id>` pod to complete |
| NFS mount broken after upgrade | NFS server pod was evicted and restarted on a different node | Verify NFS server is Running: `kubectl get pods -n tenant-slurm -l app=nfs-server` |
| MOCO MySQL unhealthy after upgrade | cert-manager evicted, certs expired | Run your provider's toleration patch script, then restart cert-manager |
| Partitions still in DRAIN after upgrade | Forgot to restore partitions | `scontrol update PartitionName=ALL State=UP` |

## Quick Reference

```bash
# Full upgrade workflow (copy-paste, replace <provider>)
export SUNK_VERSION=8.3.0
kubectl get configmap slurm-slurm-conf -n tenant-slurm -o yaml > gres-backup.yaml
echo "[API-ACCESS-TOKEN]" | helm registry login sunk.cwcr.io --username [EMAIL] --password-stdin
helm upgrade sunk oci://sunk.cwcr.io/charts/sunk --version "$SUNK_VERSION" \
  -f helm-values/base/sunk-values.yaml \
  -f helm-values/<provider>/sunk-values.yaml \
  -n sunk
helm upgrade slurm oci://sunk.cwcr.io/charts/slurm --version "$SUNK_VERSION" \
  -f helm-values/base/slurm-values.yaml \
  -f helm-values/<provider>/slurm-values.yaml \
  -n tenant-slurm
kubectl get slurmcluster -n tenant-slurm
bash infrastructure/<provider>/sunk-post-upgrade.sh

# CPU-only cluster: same helm upgrades, then
bash infrastructure/<provider>/sunk-post-upgrade.sh --skip-gres
```
