---
name: configure-sunk-authentik-sssd
description: |
  NOT AVAILABLE ON SUNK 8.x: SSSD was removed in SUNK 8.0, so SUNK can no
  longer resolve users from an authentik LDAP outpost via sssd. On 8.x,
  directory users go through nsscache: use the configure-sunk-user-auth
  skill instead. This skill only keeps the authentik-side pieces that do
  not depend on SSSD (what to collect from an authentik LDAP outpost, the
  throwaway authentik-minimal profile, and the NFS SSH key drop).
  Use when: "configure authentik for SUNK", "deploy authentik LDAP for
  Slurm", "set up sssd on SUNK", "wire authentik to Slurm", "switch from
  local users to authentik".
---

# Configure SUNK to resolve users from authentik via sssd

> **Not available on SUNK 8.x.** SSSD was removed in SUNK 8.0. The slurm
> chart no longer has any SSSD values, and no pod runs an `sssd` sidecar,
> so the procedure this skill used to describe cannot work on 8.x.
>
> On SUNK 8.x, directory users come only from **nsscache** (SCIM, or LDAP
> with `source: ldap`). Use the
> [`configure-sunk-user-auth`](../configure-sunk-user-auth/SKILL.md) skill.
>
> Pointing nsscache at an authentik LDAP outpost has **not been tested in
> this kit**, so this skill does not give Helm values for it. Do not
> improvise an SSSD replacement: stop here and tell the user that the
> authentik path needs the nsscache route validated first.

What is left below are the authentik-side pieces that do not depend on
SSSD. They are useful input when you set up nsscache against authentik
with `configure-sunk-user-auth`.

If you don't already run authentik, **don't pick this path first.** The
simple default (`bootstrap-sunk-local-user`) gets you to `ssh` in one
command.

## Prerequisites

- SUNK 8.x deployed and healthy (`kubectl get pod -n tenant-slurm slurm-login-users-0`
  shows the pod `Running`, and `kubectl get slurmcluster -n tenant-slurm`
  shows `Ready`).
- Authentik already running somewhere reachable from the cluster (same
  namespace, different namespace, or external), with its LDAP outpost
  deployed.
- An authentik service account (bind DN) with read access to the user
  subtree, and its password handy.

If you're standing up authentik from scratch in a sandbox, see
`infrastructure/universal/authentik-minimal/` - a single-node authentik
profile that fits on a 2-node `e2-standard-4` or `m5.large`-class cluster.

## What to collect from authentik

These are properties of the authentik LDAP outpost, not SUNK values. Have
them ready before you configure nsscache.

| Item                 | Typical value                                                        | Notes                                                                                                   |
|----------------------|----------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| LDAP URI             | `ldap://authentik-outpost-ldap-outpost.authentik.svc.cluster.local`  | In-cluster outpost Service. Use `ldaps://` only if the outpost has TLS.                                 |
| Bind DN              | *required, no default*                                               | e.g. `cn=ldapsvc,dc=example,dc=com`. Service account in authentik.                                      |
| Bind password        | *required, no default*                                               | Goes into the Secret that `nsscache.existingSecret` names (see `configure-sunk-user-auth`, Step 2).     |
| Search base          | *required, no default*                                               | e.g. `dc=example,dc=com`.                                                                               |
| User object class    | `user` (authentik default)                                           | Not `posixAccount`. A filter on the wrong object class matches nothing.                                 |
| Group object class   | `group` (authentik default)                                          | Not `posixGroup`.                                                                                       |
| Username attribute   | `cn`                                                                 | Some deployments store the POSIX username in another attribute. Match your authentik convention.        |
| Login group          | `slurm-users`                                                        | The group whose members should be able to log in.                                                       |

Check that the outpost is reachable from the cluster before touching SUNK:

```bash
kubectl get svc -n authentik authentik-outpost-ldap-outpost
```

## Drop the first SSH key

Keys can live on the shared NFS home, independent of the directory
backend. Reuse the simple-path helper:

```bash
./infrastructure/universal/add-sunk-user.sh update-key \
    --login-pod slurm-login-users-0 \
    --username <canary_user> \
    --ssh-key "$(cat ~/.ssh/id_ed25519.pub)"
```

`update-key` skips the useradd step and reads UID/GID/home from the
login pod's passwd entries, so the user must already resolve there
(`getent passwd <canary_user>` on the login pod).

## Validation profile: authentik-minimal

Never used authentik and want a throwaway instance to test against? Use
the profile in `infrastructure/universal/authentik-minimal/`:

```bash
cd infrastructure/universal/authentik-minimal
./install.sh                 # helm install authentik in its own ns
./seed-test-users.sh         # create test_user_1 + test_user_2 with UID/GID/sshPublicKey
./teardown.sh                # helm uninstall + ns delete when done
```

The profile is sized for a 2-node e2-standard-4 (GKE) or m5.large (EKS),
2-4 GiB RAM for authentik total.

## Troubleshooting

| Symptom                                                    | Likely cause                                   | Fix                                                                                                                       |
|------------------------------------------------------------|------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------|
| A values file still has SSSD blocks                        | Values written for a pre-8.0 chart             | Remove them. SSSD does not exist on 8.x. Use nsscache (`configure-sunk-user-auth`).                                       |
| LDAP queries to the outpost hang                           | Outpost not reachable from the pod network     | `kubectl get svc -n authentik authentik-outpost-ldap-outpost`; if no ClusterIP, the outpost deployment hasn't registered  |
| `Permission denied (publickey)` even though user resolves  | No `authorized_keys` file for the user         | Drop the key with `add-sunk-user.sh update-key`; default path is `/home/%u/.ssh/authorized_keys` on NFS                   |

## See also

- [`skills/universal/configure-sunk-user-auth/SKILL.md`](../configure-sunk-user-auth/SKILL.md) - the nsscache path, which is the only directory integration on SUNK 8.x.
- [`infrastructure/universal/authentik-minimal/README.md`](../../infrastructure/universal/authentik-minimal/README.md) - the throwaway authentik profile for validation.
- [`skills/universal/bootstrap-sunk-local-user/SKILL.md`](../bootstrap-sunk-local-user/SKILL.md) - the simple default path; useful even on authentik clusters for key drops + sacctmgr association.
- [`docs/universal/ssh-access.md`](../../../docs/universal/ssh-access.md) - decision table comparing the user-provisioning paths.
