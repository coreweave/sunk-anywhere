# Pulling SUNK images on a non-CoreWeave cluster

## Problem

SUNK uses two sets of container images. The Slurm images are published to
public GHCR. The SUNK operator image (also run by the syncer and scheduler)
defaults to a CoreWeave-internal registry; on your own cluster you pull it from
`sunk.cwcr.io` with a pull secret instead. On an air-gapped cluster you mirror
both sets into a registry your nodes can reach. This page shows how.

## Prerequisites

- A working `kubectl` context for your cluster.
- Outbound network access to `ghcr.io` and `sunk.cwcr.io` from your nodes, or a
  private registry you can mirror into (see
  [Air-gapped clusters](#air-gapped-clusters)).
- A CoreWeave API access token for `sunk.cwcr.io` (see your provider's
  deployment guide).
- The base values files from this repo, `helm-values/base/sunk-values.yaml` and
  `helm-values/base/slurm-values.yaml`, which you layer under your provider
  overlay on every `helm install`.

## Slurm images (public GHCR)

The values files do not pin Slurm image repositories or tags. Each chart
release defaults to the Slurm version it pairs with, from public GHCR
repositories on Ubuntu 24.04:

| Image repository | Used by (defaults) | Tag (SUNK 8.3.0) |
|------------------|--------------------|------------------|
| `ghcr.io/coreweave/slurm-containers/controller` | controller (slurmctld), rest, accounting | `v25.11.8-coreweave.2-ubuntu24.04` |
| `ghcr.io/coreweave/slurm-containers/controller-extras` | login, compute | `v25.11.8-coreweave.2-ubuntu24.04` |

The control plane default comes from `slurmCluster.spec.slurmImage.{repository,tag}`,
which the base values leave unset. GPU NodeSets use a CUDA variant of the
compute image, selected by `compute.cudaVersion` (operator default `13.0`), so
treat this table as the base default, not the complete set. To see the exact
images your deployment runs, list them from the pods (see
[Verify it worked](#verify-it-worked)).

Because these are public, no `imagePullSecret` is required for them on a
connected cluster. Chart dependencies you install separately (MOCO, cert-manager)
pull from their own public registries.

## SUNK operator image (sunk.cwcr.io)

The base values already point the operator image at `sunk.cwcr.io` and name the
pull secret. In `helm-values/base/sunk-values.yaml` (the operator itself):

```yaml
imagePullSecrets:
  - name: sunk-registry

operator:
  image:
    repository: sunk.cwcr.io/operator
```

In `helm-values/base/slurm-values.yaml` (the syncer and scheduler, which run
the same image):

```yaml
slurmCluster:
  spec:
    sunkImage:
      repository: sunk.cwcr.io/operator
    imagePullSecrets:
      - name: sunk-registry
```

As long as you layer the base values, the only thing left to do is create the
`sunk-registry` secret in **each** namespace a chart is installed into (the
operator namespace and the Slurm namespace):

```bash
kubectl create secret docker-registry sunk-registry --namespace [NAMESPACE] \
  --docker-server=sunk.cwcr.io --docker-username=[EMAIL] --docker-password=[API-ACCESS-TOKEN]
```

`slurmCluster.spec.imagePullSecrets` covers the control plane and the compute
NodeSet pods. Login pods do not use it.

## Verify it worked

Before installing, confirm your environment can actually pull a Slurm image:

```bash
docker pull ghcr.io/coreweave/slurm-containers/controller:v25.11.8-coreweave.2-ubuntu24.04
```

After `helm install`, the definitive check is that no pod is stuck pulling:

```bash
kubectl get pods -n sunk
kubectl get pods -n tenant-slurm
# Any ImagePullBackOff / ErrImagePull means the node could not pull the image.
kubectl describe pod -n tenant-slurm <pod> | grep -A3 Events
```

To list every image the deployment references:

```bash
kubectl get pods -n tenant-slurm -o jsonpath='{range .items[*].spec.containers[*]}{.image}{"\n"}{end}' | sort -u
kubectl get pods -n sunk -o jsonpath='{range .items[*].spec.containers[*]}{.image}{"\n"}{end}' | sort -u
# Slurm images should read ghcr.io/coreweave/... and the operator image
# sunk.cwcr.io/operator; none should point at an internal CoreWeave registry
# hostname.
```

Rendering the chart with `helm template` is not enough for this check: in 8.x
the `slurm` chart renders only the `SlurmCluster` and `NodeSet` resources, and
the operator fills in every image you left unset.

## Air-gapped clusters

If your nodes cannot reach `ghcr.io` or `sunk.cwcr.io`, mirror the images into a
registry they can reach, then point the charts at it. This repo does not ship a
mirroring tool; the steps are yours to run.

1. Enumerate the images your configuration actually uses (so you do not miss
   provider-specific ones such as the CUDA compute image), for example with the
   `kubectl get pods ... jsonpath` command above on a connected cluster running
   the same values. Then pull and re-push each to your registry, preserving the
   tag:

   ```bash
   # Mirror each one, preserving the tag, e.g.:
   TAG=v25.11.8-coreweave.2-ubuntu24.04
   for img in controller controller-extras; do
     docker pull  ghcr.io/coreweave/slurm-containers/$img:$TAG
     docker tag   ghcr.io/coreweave/slurm-containers/$img:$TAG \
                  registry.internal.example.com/sunk/$img:$TAG
     docker push  registry.internal.example.com/sunk/$img:$TAG
   done
   ```

   Mirror the operator image (`sunk.cwcr.io/operator`, tagged with the chart
   version) the same way.

2. Override the image repositories in your provider overlay so every component
   points at your mirror. For example:

   ```yaml
   # slurm-values.yaml
   slurmCluster:
     spec:
       slurmImage:
         repository: registry.internal.example.com/sunk/controller
       sunkImage:
         repository: registry.internal.example.com/sunk/operator
   login:
     common:
       pod:
         image:
           repository: registry.internal.example.com/sunk/controller-extras
   compute:
     nodes:
       cpu-workers:
         image:
           repository: registry.internal.example.com/sunk/controller-extras
       gpu-workers:
         image:
           repository: registry.internal.example.com/sunk/<cuda-compute-image>

   # sunk-values.yaml
   operator:
     image:
       repository: registry.internal.example.com/sunk/operator
   ```

   `controller`, `rest` and `accounting` follow `slurmCluster.spec.slurmImage`
   unless you set a per-component `image` override.

3. If your mirror requires authentication, create an image pull secret in both
   namespaces and list it under `imagePullSecrets` (sunk chart) and
   `slurmCluster.spec.imagePullSecrets` (slurm chart), in place of
   `sunk-registry`. See [helm-values-reference.md](helm-values-reference.md).
   `slurmCluster.spec.imagePullSecrets` does not cover login pods.

## Troubleshooting

- **`ErrImagePull` / `ImagePullBackOff` on a Slurm image.** Confirm the
  node, not just your laptop, has egress to `ghcr.io:443`. Network policy or a
  private subnet without a NAT path is the usual cause.
- **`ErrImagePull` / `ImagePullBackOff` on the operator, syncer or scheduler.**
  The `sunk-registry` secret is missing from that pod's namespace, or the API
  access token in it is wrong or expired. Recreate the secret in both
  namespaces.
- **Image references point at an internal CoreWeave host.** You did not layer
  the base values, or an overlay cleared `operator.image.repository` or
  `slurmCluster.spec.sunkImage.repository`. Re-check the image list from the
  pods above.
- **Pull works for `controller` but not a dependency** (MOCO, cert-manager).
  Those are separate charts with their own images; treat their registries
  independently.

## See also

- [adapting-sunk-to-your-cluster.md](adapting-sunk-to-your-cluster.md): the full list of off-CoreWeave adaptations.
- [helm-values-reference.md](helm-values-reference.md): annotated values for all charts.
- [README.md](../README.md): provider tracks and the base-plus-overlay install pattern.
