# How SSH access works on SUNK

A common first-touch mental model is that SUNK exposes an HTTP endpoint you
log into with credentials from a Kubernetes Secret. It doesn't. SSH on SUNK
is plain OpenSSH, running inside the login pod, listening on port 22,
exposed through a Kubernetes Service. This page explains the whole path so
you can debug any step.

## Pick your path

Ways to populate Linux users + SSH keys onto a SUNK cluster. Pick one
per cluster. They share the same endpoint plumbing (sections 1-2 below)
and differ only in how users land inside the pod (section 3).

| Path | When to pick it | Skill / Doc | Status on `sunk-anywhere` |
|------|-----------------|-------------|----------------------------|
| **Simple: SSH key + Linux user + sacctmgr** | Small teams, first-touch verification, demos, no existing identity stack. One user per invocation. | [`bootstrap-sunk-local-user`](../../skills/universal/bootstrap-sunk-local-user/SKILL.md) | **Default.** Recommended starting point. |
| **nsscache (LDAP or SCIM)** | You have a directory (or deploy the in-cluster OpenLDAP starter) and need cross-pod identity and directory-managed users. | [`user-provisioning.md`](user-provisioning.md) and the `nsscache` block in `helm-values/base/slurm-values.yaml` | **Opt-in.** `nsscache.enabled: false` in the base values. |
| **authentik + sssd** | - | [`configure-sunk-authentik-sssd`](../../skills/universal/configure-sunk-authentik-sssd/SKILL.md) | **Not available on SUNK 8.x.** SSSD was removed in SUNK 8.0. Use nsscache (LDAP or SCIM) instead. |
| **CoreWeave IAM + nsscache + SCIM** | CoreWeave Cloud customers only. | CoreWeave Cloud Console docs. | **Not available on sunk-anywhere.** See note below. |

> **CoreWeave IAM SCIM note:** SUNK on CoreWeave Cloud is provisioned
> differently: CW IAM pushes POSIX users via SCIM into a cluster-managed
> nsscache. That pipeline depends on CoreWeave control-plane components
> that do not exist on EKS/GKE. If you're reading this doc, you're on a
> managed cluster outside CW Cloud and the CW IAM path is not available to
> you: pick the simple path, or nsscache against your own LDAP or SCIM
> directory.

**On the simple path, SSH keys live on shared NFS** at
`/home/<user>/.ssh/authorized_keys`: sshd reads
`AuthorizedKeysFile /home/%u/.ssh/authorized_keys` on the NFS mount.
SSSD (and with it `sss_ssh_authorizedkeys` key serving) is not available
on SUNK 8.x.

## What's actually running

```
                 laptop                 cluster
                 ─────                  ─────────────────────────────────────
                                        ┌────────────────────────────────────┐
                                        │ Service: slurm-login-users         │
ssh -i key \                            │ type: LoadBalancer (EKS)           │
   user@<HOST> ────────> 22 ──────────> │   or ClusterIP  (GKE default)      │
                                        │   or NodePort                      │
                                        └──────────────┬─────────────────────┘
                                                       │
                                        ┌──────────────┴─────────────────────┐
                                        │ Pod: slurm-login-users-0           │
                                        │  Container: sshd (openssh)         │
                                        │  Port: 22                          │
                                        │  Reads: /home/$USER/.ssh/authorized_keys
                                        │  Mount: NFS /home (RWX)            │
                                        └────────────────────────────────────┘
```

Three questions decide whether SSH works:
1. Can your laptop reach `<HOST>:22`? (Service type + firewall)
2. Does `<HOST>` route to the login pod's sshd? (Service selector, pod
   health)
3. Does sshd let you in? (authorized_keys populated, user resolvable)

Each section below answers one of the three.

## 1. Reaching the login pod from your laptop

### EKS: Network Load Balancer

`helm-values/eks/slurm-values.yaml` exposes the login service as a
LoadBalancer with NLB annotations:

```yaml
login:
  common:
    service:
      type: LoadBalancer
      externalTrafficPolicy: Cluster
      annotations:
        service.beta.kubernetes.io/aws-load-balancer-type: nlb
        service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
        service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
        service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled: "true"
```

There is one Service per login StatefulSet. The kit declares a single
login group (`users`), so this is one NLB on the `slurm-login-users`
Service.

After `helm install`:

```bash
kubectl get svc -n tenant-slurm slurm-login-users
# NAME                TYPE           EXTERNAL-IP                                 PORT(S)
# slurm-login-users   LoadBalancer   abc123.elb.us-east-1.amazonaws.com          22:30237/TCP
HOST=$(kubectl get svc -n tenant-slurm slurm-login-users -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
```

Security group: the NLB itself is wide open but it targets the worker
nodes' ENIs. You must allow inbound TCP/22 on the worker-node SG from your
laptop's public IP (or 0.0.0.0/0 for open clusters):

```bash
MYIP=$(curl -s ifconfig.me)
SG=$(aws eks describe-cluster --name sunk-eks --query 'cluster.resourcesVpcConfig.clusterSecurityGroupId' --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$MYIP/32"
```

### GKE: ClusterIP + port-forward (default) or LoadBalancer (opt-in)

The GKE path keeps the login service as ClusterIP by default to dodge
egress cost; customers port-forward from their laptop:

```bash
kubectl port-forward -n tenant-slurm svc/slurm-login-users 2222:22
ssh -i ~/.ssh/id_ed25519 -p 2222 user@localhost
```

If you want a public IP, set `login.common.service.type: LoadBalancer` in
your values overlay. GKE will provision a Google network LB automatically; no
annotations required for a basic L4. Add a firewall rule to let your IP
reach port 22.

### NodePort (any cloud, any cluster)

If you override `login.common.service.type: NodePort`, the login service gets a random
port in 30000-32767 on every node. Either node's public IP routes kube-proxy
traffic to the pod, regardless of which node the pod is on:

```bash
kubectl get svc -n tenant-slurm slurm-login-users
# NAME                TYPE       PORT(S)
# slurm-login-users   NodePort   22:30237/TCP
PORT=$(kubectl get svc -n tenant-slurm slurm-login-users -o jsonpath='{.spec.ports[0].nodePort}')
NODE_IP=$(kubectl get node -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}')
ssh -p "$PORT" user@"$NODE_IP"
```

## 2. Service to Pod routing

If `ssh -v` says "connected to HOST:22" and then hangs or closes, the
Service routes to the node but the pod isn't accepting. Check:

```bash
kubectl get pod -n tenant-slurm slurm-login-users-0
# Expect: Running with every container ready. If Pending -> resources or node affinity (login.common.pod.affinity). If only some containers are ready -> look at the sshd container specifically.
kubectl describe svc -n tenant-slurm slurm-login-users | grep Endpoints
# Expect: <pod-ip>:22. If empty, the service selector isn't matching any pod.
kubectl logs -n tenant-slurm slurm-login-users-0 -c sshd --tail=30
# Expect: "Server listening on 0.0.0.0 port 22." at startup.
```

Login pods are created per POSIX group listed in `login.groups`: each
entry with `groupPods: true` gets one shared StatefulSet and Service
named `<release>-login-<group>`. The kit declares the group `users`, so
you get:
- `slurm-login-users` - the Service (and StatefulSet) for the shared
  login pod `slurm-login-users-0`. This is the one to SSH to.
- `slurm-login-all-users` - a headless Service that also exists.

With `login.groups` empty there are no login pods at all.

## 3. Who can log in

sshd inside the login pod uses the operator-generated `/etc/ssh/sshd_config`
(ConfigMap `slurm-sshd-conf`; manual edits are reverted): public-key
auth enabled, password auth disabled, `AuthorizedKeysFile` pointing at
`%h/.ssh/authorized_keys` (the user's NFS home). The supported paths
differ only in how `/etc/passwd` and `/home/<user>/.ssh/authorized_keys`
get populated.

### Path A: Simple (default) - `bootstrap-sunk-local-user` skill

You run `infrastructure/universal/add-sunk-user.sh add --username alice
--uid 1001 --gid 1001 --email alice@example.com --ssh-key "$(cat
~/.ssh/id_ed25519.pub)"`. The helper creates a Linux account on the login
pod, writes `authorized_keys` on the shared NFS, and registers the user
with slurmdbd so `sbatch` works without `sacctmgr add user` first. One
user per invocation. Idempotent.

- **Rotation**: `add-sunk-user.sh update-key --username alice --ssh-key ...`
- **Removal**: `add-sunk-user.sh remove --username alice --confirm`
  (removes Linux user + Slurm association; preserves sacct history)
- **Scope**: user is resolvable on the login pod only. The 8.x chart has
  no values knob that adds local users to the controller or compute pods;
  for identity on every pod use Path B (nsscache). See the skill's Step 2
  or `infrastructure/universal/user-provisioning.md`.

### Path B: nsscache (LDAP or SCIM)

You point nsscache at a directory (your own LDAP, the in-cluster OpenLDAP
starter, or a SCIM endpoint) and set `nsscache.enabled: true`. The
operator runs nsscache as the `slurm-nsscache` Deployment and generates
`nsswitch.conf`, so directory users resolve on the Slurm pods. See
[`user-provisioning.md`](user-provisioning.md) for the values and the
verification checklist. If you enable nsscache, use a `login.groups`
name that exists in your directory.

### authentik + sssd: not available on SUNK 8.x

SSSD was removed in SUNK 8.0 (the `directoryService`, `sssdContainer`
and `userLookupContainer` values no longer exist), so the
`configure-sunk-authentik-sssd` path cannot work as written on 8.x.
Directory users come only from nsscache (LDAP or SCIM): use Path B
above. Pointing nsscache at an authentik LDAP outpost has not been
validated on sunk-anywhere.

### Which path do I have?

```bash
# Is nsscache running? The Deployment exists only when nsscache.enabled is true.
kubectl get deployment -n tenant-slurm slurm-nsscache && echo "nsscache path" || echo "simple path"

# The NSSCACHE column shows the same thing per cluster
kubectl get slurmcluster -n tenant-slurm
```

## What SUNK does NOT have

- **No HTTP login endpoint.** `slurm-login-users` is port 22/tcp, not 80 or 443.
  There is no web terminal out of the box. (You can layer one via SkyPilot,
  Open OnDemand, or similar, but that's separate.)
- **No Kubernetes-Secret-based auth.** Your SSH key doesn't live in a
  `Secret`. The operator provisions the `login.sshKeyVolume` PVC (`slurm-ssh-host-keys`) for the login pod's
  *host keys* (so sshd's identity is stable across restarts), not for user
  keys.
- **No automatic user creation from `kubectl auth`.** Cluster-admin on
  Kubernetes does not give you a UNIX account on the login pod. You must
  provision users explicitly via one of the paths above.

## See also

- [`skills/universal/bootstrap-sunk-local-user/SKILL.md`](../../skills/universal/bootstrap-sunk-local-user/SKILL.md) - simple path walkthrough.
- [`skills/universal/configure-sunk-authentik-sssd/SKILL.md`](../../skills/universal/configure-sunk-authentik-sssd/SKILL.md) - authentik+sssd walkthrough (SSSD is not available on SUNK 8.x).
- [`infrastructure/universal/add-sunk-user.sh`](../../infrastructure/universal/add-sunk-user.sh) - the helper script for NFS key drops.
- [`infrastructure/universal/user-provisioning.md`](../../infrastructure/universal/user-provisioning.md) — the simple path's attributes, limitations, and compute-pod identity options.
- [`docs/universal/user-provisioning.md`](user-provisioning.md) - nsscache (LDAP/SCIM) reference.
- [`docs/universal/troubleshooting.md`](troubleshooting.md) section "User Authentication" — the usual failure modes (Permission denied publickey, user not found, home dir permissions).
