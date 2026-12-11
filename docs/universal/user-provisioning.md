# User Provisioning

> **Heads up - this doc is the nsscache (LDAP/SCIM) reference only.**
>
> - For the **simple default** (SSH key + local user + sacctmgr on the
>   login pod), see the [`bootstrap-sunk-local-user`
>   skill](../../skills/universal/bootstrap-sunk-local-user/SKILL.md).
> - The **authentik + sssd** path is **not available on SUNK 8.x**: SSSD
>   was removed in SUNK 8.0. Directory users come only from nsscache
>   (LDAP or SCIM), which is what this doc covers.
> - For an **overview comparing the paths**, see
>   [`ssh-access.md`](ssh-access.md).
>
> nsscache is disabled in the kit (`nsscache.enabled: false` in
> `helm-values/base/slurm-values.yaml`; the operator default is enabled,
> so the explicit `false` matters). The CW IAM SCIM integration that
> SUNK on CoreWeave Cloud feeds into nsscache is not available outside
> CW Cloud.

How users, groups, and SSH keys flow from a directory service into SUNK pods. This is a conceptual overview and reference.

## Provisioning Pipeline

All three provisioning paths follow the same pipeline:

```
Directory Source        nsscache Deployment      K8s Secrets          Slurm Pods
(LDAP / AD / SCIM) --> (queries + syncs) -----> (passwd, group, --> (projected volumes
                                                  shadow, sshkey      at /etc/nsscache/)
                                                  cache files)
```

1. A directory source holds POSIX user/group records and SSH public keys.
2. nsscache runs as the `slurm-nsscache` Deployment (created by the operator when `nsscache.enabled: true`) and queries that source every `nsscache.fetchInterval` seconds (default: 60).
3. nsscache writes cache files (passwd.cache, group.cache, shadow.cache, sshkey.cache) and stores them as Kubernetes Secrets.
4. The operator projects those Secrets into every pod (login, compute, controller) at `/etc/nsscache/`.
5. The operator generates `/etc/nsswitch.conf` (there is no `nsswitchConfig` value), so `getent passwd <user>` resolves users from the cache.
6. sshd uses an `AuthorizedKeysCommand` that reads `sshkey.cache` to authenticate SSH connections.

> Steps 3, 4 and 6 (Secret-backed cache files, the `/etc/nsscache/` mount and the `sshkey.cache` lookup) describe the pipeline as it was documented for this kit and have not been re-verified on SUNK 8.x.

## Directory Backends

### Path 1: In-Cluster OpenLDAP

Best for evaluation, small teams, or environments without existing directory services.

- Deploy OpenLDAP as a single-replica Deployment in the `tenant-slurm` namespace.
- Users are defined in an LDIF seed ConfigMap.
- SSH keys are stored as `sshPublicKey` attributes using the `ldapPublicKey` objectClass.
- Adding or removing users requires updating the LDIF and redeploying (or using `ldapmodify`).

Required objectClasses:
- **Users**: `inetOrgPerson`, `posixAccount`, `shadowAccount`, `ldapPublicKey`
- **Groups**: `posixGroup`

nsscache config (every `nsscacheConfig` value must be a string: quote numbers and join lists with commas):
```yaml
nsscache:
  enabled: true
  existingSecret: nsscache-ldap-credentials
  # Seconds between directory fetches
  fetchInterval: 60
  nsscacheConfig:
    default:
      source: ldap
      cache: files
      maps: "passwd,shadow,group"
      ldap_uri: "ldap://openldap.tenant-slurm.svc.cluster.local:389"
      ldap_base: "dc=example,dc=local"
      ldap_bind_dn: "cn=readonly,dc=example,dc=local"
      ldap_rfc2307bis: "0"
      ldap_scope: sub
```

The full block, including the per-map `ldap_filter` entries, is in `helm-values/base/slurm-values.yaml`.

### Path 2: Existing LDAP or Active Directory

Best for enterprises with an existing directory. Point nsscache at the corporate LDAP:

```yaml
nsscache:
  nsscacheConfig:
    default:
      source: ldap
      ldap_uri: "ldap://corp-ldap.example.com:389"
      ldap_base: "dc=corp,dc=example,dc=com"
      ldap_bind_dn: "cn=sunk-reader,ou=service-accounts,dc=corp,dc=example,dc=com"
      ldap_rfc2307bis: "1"   # "1" for Active Directory / RFC 2307bis
      ldap_scope: sub
```

For Active Directory, use `ldap_rfc2307bis: "1"` and adjust LDAP filters to match your schema. AD stores SSH keys differently; you may need the `msDS-cloudExtensionAttribute` or a custom schema extension.

### Path 3: SCIM (Okta, Azure AD)

Best for cloud-first organizations using identity providers with SCIM support:

```yaml
nsscache:
  nsscacheConfig:
    default:
      source: scim
      scim_base_url: "https://your-scim-endpoint.example.com/scim/v2"
    sshkey:
      scim_path_username: userName
      scim_path_ssh_keys: urn:ietf:params:scim:schemas:extension:posix:2.0:User/sshPublicKey
```

Use `nsscache.existingSecret` to store the SCIM auth token. SCIM is the operator's default nsscache source in 8.x, but the `scim_*` keys above have not been re-verified against SUNK 8.x in this kit.

## SSH Key Authentication Flow

```
+----------+     +--------------+     +------------------+     +---------------+
|  Admin   |---->|   Directory  |---->|  nsscache        |---->| K8s Secrets   |
| (LDIF/   |     |  (LDAP/AD/   |     |  (Deployment)    |     | (cache files) |
|  SCIM)   |     |   SCIM)      |     |                  |     |               |
+----------+     +--------------+     +------------------+     +-------+-------+
                                                                       |
                                                                       | projected
                                                                       | volume
                                                                       v
+----------+     +--------------+     +------------------+     +---------------+
|  User    |---->|   sshd       |---->| AuthorizedKeys   |---->| sshkey.cache  |
| (ssh)    |     |  (login pod) |     | Command (python)  |     | (/etc/nsscache)|
+----------+     +--------------+     +------------------+     +---------------+
```

1. Admin adds an SSH public key to the directory (LDIF attribute, SCIM field, etc.).
2. nsscache (the `slurm-nsscache` Deployment) syncs keys into `sshkey.cache` (format: `username:ssh-ed25519 AAAA...`).
3. nsscache stores the cache as a K8s Secret (`slurm-nsscache-sshkey`).
4. The Secret is projected into all Slurm pods at `/etc/nsscache/sshkey.cache`.
5. User runs `ssh username@<login-node>`.
6. sshd invokes `AuthorizedKeysCommand` (a Python script that reads sshkey.cache).
7. Script returns matching public keys; sshd validates the offered key against them.

> This key flow (the `sshkey` map, the Secret name and the `AuthorizedKeysCommand` script) has not been re-verified on SUNK 8.x. The kit's base values sync only `maps: "passwd,shadow,group"`; with those, SSH keys stay on NFS at `/home/<user>/.ssh/authorized_keys`.

### Where this is configured

In SUNK 8.x the slurm chart renders only the `SlurmCluster` and `NodeSet` resources. The operator builds the `slurm-nsscache` Deployment, `nsswitch.conf` and the sshd configuration (ConfigMap `slurm-sshd-conf`) from the `nsscache` values, and reverts manual edits to the ConfigMaps it manages. There are no chart templates or scripts to edit: change the values instead.

| Value | Purpose |
|-------|---------|
| `nsscache.enabled` | Turns the pipeline on. Operator default is enabled; the kit sets `false` |
| `nsscache.existingSecret` | Secret holding the directory credentials (LDAP bind password or SCIM token) |
| `nsscache.fetchInterval` | Seconds between directory fetches (integer, default 60) |
| `nsscache.nsscacheConfig.*` | nsscache.conf settings per map. Every value must be a string |

## OpenLDAP Quick Start

Minimal steps to get OpenLDAP running for evaluation. For full details, see the skill guide.

1. Create `infrastructure/openldap.yaml` with a Deployment, Service, and seed ConfigMap.
   - Use the `copy-seed` init container pattern (ConfigMap volumes are read-only in most providers).
   - Set `LDAP_REMOVE_CONFIG_AFTER_SETUP=false` to prevent the image from deleting seed LDIFs.
2. Apply: `kubectl apply -f infrastructure/openldap.yaml`
3. Create the bind secret with key `nsscache-ldap-password`: `kubectl create secret generic nsscache-ldap-credentials --from-literal=nsscache-ldap-password='readonly' -n tenant-slurm` (or run `infrastructure/universal/create-ldap-bind-secret.sh`).
4. In the `nsscache:` block of `helm-values/base/slurm-values.yaml` (or your overlay), set `enabled: true` and update `ldap_uri`, `ldap_base` and `ldap_bind_dn`. Use a `login.groups` name that exists in your directory.
5. Run `helm upgrade` on the slurm chart and restart the login pod (`slurm-login-users-0` for the kit's `users` group).
6. Verify with `getent passwd <username>` from within the login pod.

## Verification Checklist

Run these checks after any provisioning change to confirm the pipeline is working end-to-end.

### Directory layer

```bash
# Verify LDAP entries are accessible (OpenLDAP example)
kubectl exec -n tenant-slurm deployment/openldap -- \
  ldapsearch -x -H ldap://localhost -b "dc=example,dc=local" \
  -D "cn=readonly,dc=example,dc=local" -w "readonly" \
  "(objectClass=posixAccount)" uid uidNumber sshPublicKey
```

### nsscache layer

```bash
# Check the nsscache Deployment exists and is ready (NSSCACHE column on the SlurmCluster)
kubectl get deployment -n tenant-slurm slurm-nsscache
kubectl get slurmcluster -n tenant-slurm

# Check nsscache logs for errors
kubectl logs -n tenant-slurm deploy/slurm-nsscache --tail=50
```

### Pod layer (user resolution)

```bash
# Verify user resolves via NSS
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- getent passwd <username>
# Expected: username:x:UID:GID:Full Name:/home/username:/bin/bash

# Verify group membership
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- id <username>

# Verify SSH key cache is populated (only if you sync the sshkey map; not re-verified on SUNK 8.x)
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- cat /etc/nsscache/sshkey.cache
# Expected: username:ssh-ed25519 AAAA...
```

### SSH layer

```bash
# Port-forward and test SSH login
kubectl port-forward -n tenant-slurm svc/slurm-login-users 2222:22 &
ssh -i <private-key> -p 2222 -o StrictHostKeyChecking=no <username>@localhost
```

### Slurm layer

```bash
# Verify user can submit jobs
kubectl exec -n tenant-slurm slurm-login-users-0 -c sshd -- su - <username> -c 'srun --mem=100 whoami'
# Expected: <username>
```

## Common Pitfalls

| Problem | Cause | Fix |
|---------|-------|-----|
| nsscache logs "Source map empty" | `ldap_scope` defaults to `ONE_LEVEL`, missing nested OUs | Set `ldap_scope: sub` |
| `getent passwd` returns nothing | Login pod has old volume mounts | Delete and recreate the pod |
| SSH key auth fails | `sshkey` map missing from nsscache config, or `ldapPublicKey` objectClass missing from LDIF | Add `sshkey` to the `maps` string (e.g. `"passwd,shadow,group,sshkey"`; not re-verified on SUNK 8.x) and verify LDIF objectClasses, or keep keys on NFS |
| Numeric or list values under `nsscacheConfig` | SUNK 8.x requires every `nsscacheConfig` value to be a string | Quote every value (`ldap_rfc2307bis: "0"`, `maps: "passwd,shadow,group"`) |
| "Permission denied" in /home | NFS home dir owned by root | `chown -R UID:GID /home/username` from the sshd container |
| Wrong LDAP filter objectClasses | Using AD classes (`user`, `group`) against OpenLDAP | Use `posixAccount`, `posixGroup`, `shadowAccount` |
