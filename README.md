# guenivir

A Talos Linux Kubernetes cluster on Proxmox. OpenTofu creates it, and
[Flux Operator](https://fluxoperator.dev) reconciles everything inside it from
this repository.

- `terraform/` creates the VMs, configures Talos, bootstraps Kubernetes and
  installs Flux Operator once.
- `k8s/clusters/<cluster_name>/` is what Flux reconciles: Flux Operator itself,
  and two Flux Kustomizations, `infrastructure` and `apps`. `apps` is applied
  only once everything in `infrastructure` is ready. `guenivir` is production
  and `guenivir-dev` is for development.
- `k8s/infrastructure/` is what both clusters run. Each cluster includes it
  from `k8s/clusters/<cluster_name>/infrastructure/`, along with its own
  addresses, names and secrets. Only storage differs entirely.
- `k8s/apps/` is the apps both clusters run, included the same way from
  `k8s/clusters/<cluster_name>/apps/`.

## Prerequisites

- Proxmox VE 8.4 or later, with the `Import` content type enabled on the image
  datastore (`local` by default).
- Hardware virtualization on the Proxmox hosts. Workers pass the host CPU
  through so that KubeVirt can run VMs, so a nested Proxmox, as on
  `guenivir-dev`, needs nested virtualization and a `host-passthrough` CPU.
- A Proxmox API token that can manage VMs, allocate datastore space and
  templates, and use the network bridge. Image downloads also need `Sys.Audit`
  and `Sys.Modify`.
- A free static IP address for each node, reachable from where you run OpenTofu.
- `k8s/` pushed to `main` on GitHub, since Flux pulls from there.

## Create the cluster

Enter the dev shell with `nix develop` or direnv, then store the Proxmox API
token, in the form `user@realm!tokenid=secret`. The `guenivir-dev` profile sets
the Proxmox URL, `PROXMOX_VE_ENDPOINT`; for `guenivir`, store that too:

```sh
secretspec set PROXMOX_VE_API_TOKEN
```

The cluster's age key and the state passphrase come from SecretSpec, so create
the key first as described under [Secrets](#secrets), and the passphrase once
per cluster:

```sh
head -c 32 /dev/urandom | base64 | secretspec set TF_VAR_state_passphrase
```

State is kept in a private Backblaze B2 bucket, through its S3 API, and
encrypted with the passphrase before it leaves your machine. It holds the
cluster's CA keys and can't be read without the passphrase, so back the
passphrase up. Each cluster's bucket and key are in
`terraform/backends/<cluster_name>.s3.tfbackend`. Create the bucket with
"Keep all versions" so earlier states can be restored, and an application key
with read and write access to that bucket only, then store the key:

```sh
secretspec set AWS_ACCESS_KEY_ID     # the B2 keyID
secretspec set AWS_SECRET_ACCESS_KEY # the B2 applicationKey
```

B2 doesn't support the conditional writes OpenTofu's state locking needs, so
the state is not locked. Don't run two applies at once.

```sh
cd terraform
cp terraform.tfvars.example terraform.tfvars # then edit it
secretspec run -- tofu init -backend-config=backends/guenivir-dev.s3.tfbackend
secretspec run -- tofu plan -out cluster.tfplan
secretspec run -- tofu apply cluster.tfplan
```

Fetch the client credentials. Both files are gitignored:

```sh
(umask 077 && secretspec run -- tofu output -raw kubeconfig >../kubeconfig)
(umask 077 && secretspec run -- tofu output -raw talosconfig >../talosconfig)
export KUBECONFIG="$PWD/../kubeconfig" TALOSCONFIG="$PWD/../talosconfig"
kubectl get nodes
kubectl -n flux-system get fluxinstance,kustomization
```

### Node sizes

The SecretSpec profile sets `TF_VAR_environment`, which decides the size of the
nodes. To size one node differently, set its `cores` or `memory_mb` in
`terraform.tfvars`.

| Profile        | Environment | Control plane | Worker         |
| -------------- | ----------- | ------------- | -------------- |
| `guenivir-dev` | `dev`       | 2 cores, 6 GB | 4 cores, 8 GB  |
| `guenivir`     | `prod`      | 4 cores, 8 GB | 8 cores, 16 GB |

## Secrets

Secrets are committed encrypted with [SOPS](https://getsops.io), in files named
`*.sops.yaml`, and Flux decrypts them in the cluster. Each cluster has its own
age key, which [SecretSpec](https://secretspec.dev) keeps in your keyring under
a profile named after the cluster. The dev shell selects `guenivir-dev`. Pass
`-P guenivir` after the subcommand for production.

Create the key once per cluster:

```sh
age-keygen | grep AGE-SECRET-KEY | secretspec set SOPS_AGE_KEY
```

This prints the public key, which goes in `.sops.yaml`. OpenTofu gives the
private key to Flux. Back it up from `secretspec get SOPS_AGE_KEY`, since nothing
can be decrypted without it.

To add or change a secret, edit it through SOPS and list the file in the
directory's `kustomization.yaml`:

```sh
secretspec run -- sops k8s/clusters/guenivir-dev/example/secret.sops.yaml
```

## Storage

`guenivir-dev` uses local-path-provisioner, with `local-path` as the default
storage class. Volumes are directories on a worker's system disk, created by
`worker_directory_volumes = ["local-path-provisioner"]`. They are not replicated
and have no enforced size. A volume stays on the worker where its pod first
started, so the pod can only run there afterwards.

`guenivir` uses Rook, which runs Ceph on the workers that set `ceph_disk_gb`.
That adds an empty second disk to the VM. `ceph-block` is the default storage class.

The settings in `k8s/clusters/guenivir/infrastructure/rook-ceph/cluster.yaml`
are for a single worker and keep one copy of the data, so losing the disk loses
every volume. With three or more workers, raise the mon count and the pool
replica sizes.

### Backing up a volume

[VolSync](https://volsync.readthedocs.io) backs up volumes with restic to a
private Backblaze B2 bucket, one per cluster, such as `guenivir-dev-backups`. Set
the bucket's lifecycle to keep only the last version of each file. Otherwise
B2 keeps, and bills for, everything restic deletes when it prunes. Give the
cluster an application key limited to that bucket, with read and write access.

Each volume gets its own restic repository, under `<namespace>/<pvc>` in the
bucket. Put its secret in the app's namespace, in
`k8s/clusters/<cluster_name>/apps/`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: example-restic
  namespace: example
stringData:
  RESTIC_REPOSITORY: s3:https://s3.<region>.backblazeb2.com/guenivir-dev-backups/example/data
  RESTIC_PASSWORD: <random, e.g. head -c 32 /dev/urandom | base64>
  AWS_ACCESS_KEY_ID: <B2 keyID>
  AWS_SECRET_ACCESS_KEY: <B2 applicationKey>
```

Next to the app, add a `ReplicationSource`:

```yaml
apiVersion: volsync.backube/v1alpha1
kind: ReplicationSource
metadata:
  name: example-data
  namespace: example
spec:
  sourcePVC: data
  trigger:
    schedule: "17 3 * * *"
  restic:
    repository: example-restic
    copyMethod: Direct
    pruneIntervalDays: 14
    retain:
      daily: 7
      weekly: 4
      monthly: 6
    # The app's user, so the backup can read its files.
    moverSecurityContext:
      runAsUser: 1000
      runAsGroup: 1000
      fsGroup: 1000
```

`copyMethod: Direct` reads the live volume, because local-path cannot take
snapshots. A database should be backed up from a dump instead, or stopped
first. On `guenivir`, use `Snapshot` once Ceph's snapshot class is set up.

If a backup fails or misses its schedule for an hour, the
`VolSyncBackupOutOfSync` alert is emailed.

To restore, scale the app down and apply a `ReplicationDestination` that writes
into the volume:

```yaml
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata:
  name: example-data-restore
  namespace: example
spec:
  trigger:
    manual: restore-once
  restic:
    repository: example-restic
    destinationPVC: data
    copyMethod: Direct
    moverSecurityContext: # the same as the ReplicationSource's
      runAsUser: 1000
      runAsGroup: 1000
      fsGroup: 1000
```

Delete it once its status shows the restore finished, then scale the app up.
The restic password lives only in the app's `*.sops.yaml`, so restoring after
losing the cluster needs this repository and the cluster's age key. Without
the password, the backups cannot be read.

## Networking

`cni = "cilium"` replaces Talos's default Flannel and kube-proxy with Cilium. Set
it when creating a cluster, not on a running one. Both clusters need it, because
`k8s/infrastructure/` includes Cilium. LoadBalancer addresses come from
`k8s/clusters/<cluster_name>/infrastructure/load-balancer.yaml`.

## Adding an app

1. Put its manifests in `k8s/apps/<app>/` with a `kustomization.yaml`, and add
   the directory to `k8s/apps/kustomization.yaml`.
2. Add what differs per cluster, such as hostnames, in
   `k8s/clusters/<cluster_name>/apps/kustomization.yaml` as patches, and its
   secrets there as `*.sops.yaml` files.
3. Push. Flux applies it after the infrastructure is ready. If it is still not
   ready after 15 minutes, the `FluxResourceNotReady` alert is emailed.

An app that keeps data also needs its volumes backed up, see
[Backing up a volume](#backing-up-a-volume).

Every app includes the `k8s/components/app-baseline` component, which needs
the app's `kustomization.yaml` to set `namespace:`:

```yaml
namespace: example
components:
  - ../../components/app-baseline
```

It enforces the restricted pod security standard on the namespace and closes
it: Cilium blocks all traffic except DNS. Pods that need the public internet
opt in with the label `network.guenivir/internet: "true"`. VolSync's mover can
always reach B2, and CDI's importer can always download VM disk images. The app
adds only its own NetworkPolicies, such as letting the `tailscale` namespace
reach its port.

### Per-user stacks

Each user gets their own stack, in their own namespace, from
`k8s/apps/user-stack/`: OpenClaw, 9router, and Hermes agents with Syncthing
beside the librarian, and a VPS for the user's own containers.
`k8s/clusters/<cluster_name>/apps/users/<user>/`
includes it, sets the namespace `user-<user>`, adds the app baseline and the
user's secrets, and names the user's hostnames and Tailscale tag,
`tag:guenivir-user-<user>`, so only that user can reach their stack. To add a
user, copy another user's folder, change the names, create their secrets and
add the folder to the cluster's `apps/kustomization.yaml`.

### VPS

`k8s/apps/user-stack/vps/` gives each user a VPS: a Debian 13 VM with Docker,
run by [KubeVirt](https://kubevirt.io), that joins the tailnet as
`vps-<user>-dev` with the user's tag. The user logs in to it with Tailscale SSH,
so it needs no keys or passwords, and can use it as a Docker context:

```sh
ssh sphoono@vps-sphoono-dev
docker context create vps --docker host=ssh://sphoono@vps-sphoono-dev
```

The VM has 4 cores, 8 GiB of memory and a 100 GiB disk; `guenivir-dev`'s
`apps/kustomization.yaml` shrinks it to 2 cores, 4 GiB and 30 GiB. On first
boot cloud-init installs Docker and Tailscale from their own repositories, and
`unattended-upgrades` keeps the VPS up to date after that. On every boot,
`vps-setup` mounts three small disks and runs `system/setup.sh` from the
`vps-system` ConfigMap, so a change to it reaches every VPS when it restarts.
It sets the hostname, creates the user in the `docker` and `sudo` groups,
joins the tailnet if the VPS isn't already on it, and starts
[Doco-CD](https://doco.cd), described under [Stacks](#stacks). Its output is
in the VM's serial console log:

```sh
kubectl logs -n user-<user> -l app.kubernetes.io/name=vps -c guest-console-log
```

The user's folder holds the settings:

- `vps-config.yaml`, the `vps-config` ConfigMap: the user's login name, the
  VPS's hostname, the user's tag and, under `stacks`, the user's stacks folder.
  An optional `stacks-ref` makes Doco-CD follow another git reference than
  `refs/heads/main`, to try a branch.
- `vps-secrets.sops.yaml`, the `vps-secrets` Secret, edited with `sops`:
  - `oauth-client-secret`: the secret of a Tailscale OAuth client. Create it in
    the admin console under Settings, OAuth clients, with only the Auth Keys
    write scope and only the tag `tag:guenivir-user-<user>`. It can then only
    add devices with that tag, and since it never expires, a rebuilt VPS
    rejoins on its own.
  - `age-key`: the VPS's own age private key, from `age-keygen`, with which
    Doco-CD decrypts the user's stack secrets. Its public key goes in the
    user's rule in `.sops.yaml`.

The tailnet policy in `tailscale-acl` must grant the user `tcp:22` on their tag
and an `ssh` rule to log in as their user. A changed ConfigMap or Secret
reaches the VPS when it restarts, with `virtctl restart vps -n user-<user>`.
Deleting the VM deletes its disk too, and nothing backs the disk up yet.

### Stacks

`stacks/<user>/` holds a user's Docker Compose projects, one per
subdirectory, which Doco-CD on their VPS deploys. It checks the repository
every minute, starts or updates each project whose files changed, and removes
a project whose folder is deleted, keeping its volumes. `.doco-cd.yaml` in the
folder sets this up; see Doco-CD's documentation for its other settings.
Users change their folder through pull requests.

Secrets go in SOPS-encrypted files such as `secrets.sops.env`, which a project
reads with `env_file`. The user's rule in `.sops.yaml` encrypts everything in
their folder to their VPS's key and the cluster's, so Doco-CD decrypts the
files on the VPS and no other user's VPS can read them:

```sh
secretspec run -- sops stacks/<user>/<project>/secrets.sops.env
```

A new user needs a folder with a `.doco-cd.yaml`, a rule in `.sops.yaml`, and
`stacks` in their `vps-config`.

### OpenClaw

`k8s/apps/user-stack/openclaw/` runs [OpenClaw](https://docs.openclaw.ai) as a
software factory: its agents clone the repositories its GitHub App is installed
on, work on branches and open pull requests as the App's bot. Its Control UI is
at `openclaw-<user>-dev` on the tailnet. Each user needs an `openclaw-secrets`
Secret in their namespace, in
`k8s/clusters/<cluster_name>/apps/users/<user>/openclaw-secrets.sops.yaml`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openclaw-secrets
  namespace: user-<user>
stringData:
  OPENCLAW_GATEWAY_TOKEN: <openssl rand -hex 32>
  OPENCLAW_PUBLIC_ORIGIN: https://openclaw-<user>-dev.<tailnet>.ts.net
  9ROUTER_API_KEY: <a 9router API key>
```

The agents act on GitHub as a GitHub App. Create one under your account's
developer settings with no webhook, Contents and Pull requests set to read and
write, and installation limited to your account. Install it on the
repositories the factory may work on, and generate a private key. Its bot's
email is `<bot user id>+<app slug>[bot]@users.noreply.github.com`, where the id
comes from `https://api.github.com/users/<app slug>[bot]`. Then add a second
Secret, `openclaw-github-app.sops.yaml`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openclaw-github-app
  namespace: user-<user>
stringData:
  GITHUB_APP_ID: "<App ID>"
  GITHUB_APP_INSTALLATION_ID: "<installation ID, from the installation's URL>"
  GIT_BOT_NAME: <app slug>[bot]
  GIT_BOT_EMAIL: <bot user id>+<app slug>[bot]@users.noreply.github.com
  private-key.pem: |
    -----BEGIN RSA PRIVATE KEY-----
    ...
```

Only the `token-server` sidecar mounts the private key. It serves installation
tokens, which expire within the hour, on `127.0.0.1:18790` inside the pod;
`git` and the agents fetch them with `github-token`, so the agents' shell
never sees the key. Its volume is backed up nightly by VolSync, which needs an
`openclaw-restic.sops.yaml` as described in
[Backing up a volume](#backing-up-a-volume), with the repository
`openclaw/openclaw-home`.

`openclaw.json` and `AGENTS.md` only seed the volume on first start. After
that, the copies on the volume are what OpenClaw uses, so changes made in the
Control UI survive restarts. To reseed one after editing it here:

```sh
kubectl -n user-<user> exec deploy/openclaw -- rm /home/node/.openclaw/openclaw.json
kubectl -n user-<user> rollout restart deploy/openclaw
```

The pod can reach the internet but no private address ranges, so agents can't
reach the cluster, the node network or the tailnet.

Agents remember through the `openclaw-mem0` plugin, in Mem0's platform mode
under the user `openclaw-foundry`, with a `MEM0_API_KEY` in
`openclaw-secrets`. `openclaw.json` configures it, and the
`install-plugins` init container installs it from the official npm package,
which carries build provenance, whenever the volume lacks the version in
`MEM0_PLUGIN_VERSION`. Its `--accept-capabilities` consents to the plugin's
process-wide patches, which OpenClaw asks for before installing it. Installing
also points `plugins.slots.memory` at it; the seeded config leaves that out,
since a slot naming a plugin that isn't installed stops the gateway from
starting. Its config grants it conversation access, which OpenClaw requires
before a third-party plugin may recall or capture memories around each turn.

### 9router

`k8s/apps/user-stack/9router/` runs
[9router](https://github.com/decolua/9router), an OpenAI-compatible router in
front of the model providers and subscriptions configured in its dashboard, at
`9router-<user>-dev` on the tailnet. Inside the user's namespace its API is
`http://inference:20128/v1`, and every call needs one of its API keys.
[Headroom](https://github.com/headroomlabs-ai/headroom), a sidecar in the same
pod, compresses requests on the way; enable it in the dashboard under Endpoint,
Token Saver, with `http://127.0.0.1:8787`. Its compression endpoint only answers
callers on loopback, which is why it can't run as a separate Service. Each
cluster needs a `9router-secrets` Secret in the user's namespace:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: 9router-secrets
  namespace: user-<user>
stringData:
  JWT_SECRET: <random>
  API_KEY_SECRET: <random>
  MACHINE_ID_SALT: <random>
  INITIAL_PASSWORD: <first dashboard login only>
```

Set all three random values: 9router's defaults are public strings, which
would let anyone forge its API keys or sessions. Its database is backed up
nightly, which needs a `9router-restic` Secret with the repository
`9router/9router-data`, see [Backing up a volume](#backing-up-a-volume).

### Hermes

`k8s/apps/user-stack/hermes/` runs [Hermes](https://github.com/soriPhoono/hermes-agent)
agents, each a gateway with its own Matrix bot, volume and backup. `base/` is
one agent; each agent is an overlay beside it that adds the name suffix
`-<agent>`, replaces the `agent` instance label, and supplies its `config.yaml`
and `SOUL.md`. Both are replaced from Git on every start. Models come from the
user's 9router. The bots run with end-to-end encryption required, because
Element encrypts DMs and private rooms by default.

The image is built from the fork by Nix (`nix/modules/images.nix`) and pushed
to `ghcr.io/soriphoono/guenivir-hermes` by the `images` workflow whenever
`flake.lock` changes. It runs as UID 10000 from the start; upstream's image
starts as root, which Pod Security `restricted` forbids. After a push, set the
new tag in `base/deployment.yaml`.

The first agent, `librarian/`, is the only one that writes the user's Obsidian
vault: people and other agents ask it over Matrix, so writes go through one
agent instead of racing. It has file tools only (no shell, code, browser or
web), and `HERMES_WRITE_SAFE_ROOT` confines its writes to `/vault`. Its reads
are not confined: it can read anything in its own container except `.env`
files, which is why secrets go in `.env` rather than the environment. Its
`SOUL.md` carries the vault's rules: never delete, never write the journal or
`99 - Meta`.

[Syncthing](https://syncthing.net) runs in the same pod on the vault volume,
with its web UI at `syncthing-<user>-dev` and its sync port at
`syncthing-sync-<user>-dev:22000`, both on the tailnet under the user's tag.
Devices connect to it at `tcp://syncthing-sync-<user>-dev:22000`. Pods can't
reach the tailnet, so for a device the cluster must dial itself, such as an
introducer, the user's folder adds a Tailscale egress Service (see
`vps-syncthing.yaml`) with a grant for the user's tag in the tailnet policy.
The librarian sees only the synced folder's `Vault` directory, mounted at
`/vault`; a `.stignore` on the volume (per device, not in Git) keeps everything
else in the shared folder off the cluster:

````text
!/Vault
*
``` Each cluster needs, in the
user's namespace:

- `hermes-librarian-secrets`, whose keys become the agent's `.env`:
  `MATRIX_ACCESS_TOKEN` for the bot, `NINEROUTER_API_KEY` (a key of its own
  from 9router's dashboard), and later `MATRIX_RECOVERY_KEY`;
- `hermes-librarian-restic` (repository `user-<user>/hermes-data-librarian`) and
  `vault-restic` (repository `user-<user>/vault-librarian`), see
  [Backing up a volume](#backing-up-a-volume).

### Matrix

`k8s/apps/matrix/` runs a [Synapse](https://github.com/element-hq/synapse)
homeserver that every tailnet member shares, at `matrix-dev` on `guenivir-dev`,
with the permanent server name `matrix-dev.cryptic-coders.net`. It is also the
bus the agents talk over: each Hermes and OpenClaw agent gets a bot account.
Registration is closed; create accounts with the shared secret:

```sh
kubectl -n matrix exec -it deploy/synapse -- register_new_matrix_user \
  -c /secrets/secrets.yaml -u <name> http://localhost:8008
````

Its PostgreSQL runs on [CloudNativePG](https://cloudnative-pg.io), whose Barman
Cloud plugin archives WAL continuously and takes nightly base backups to B2,
kept for 14 days. Each cluster supplies, in `k8s/clusters/<cluster_name>/apps/matrix/`:

- `cluster.yaml` with the `server_name`;
- `synapse-secrets`, whose `secrets.yaml` holds `public_baseurl` and the
  `registration_shared_secret`, `macaroon_secret_key` and `form_secret`;
- `synapse-db-b2` with the B2 key for the database's backups, and
  `synapse-restic` for the signing key and media volume.

Dev doesn't federate. Production will, through its Cloudflare tunnel, which
should publish only `/_matrix/federation`, `/_matrix/key` and `/.well-known`.

## Publishing apps

A private app gets an Ingress with the class `tailscale`. This is the only way to
publish apps on `guenivir-dev`, which has the Cloudflare operator but no tunnel.

On `guenivir`, a public app gets a `TunnelBinding` next to its Service, which also
creates its DNS record:

```yaml
apiVersion: networking.cfargotunnel.com/v1alpha1
kind: TunnelBinding
metadata:
  name: example
subjects:
  - name: example # the Service
    spec:
      fqdn: example.cryptic-coders.net
tunnelRef:
  kind: ClusterTunnel
  name: guenivir
```

Use a single level of subdomain, because Cloudflare's free certificate covers no
deeper. To route through Traefik, set `target` beside `fqdn` to
`http://traefik.traefik.svc.cluster.local` and add an `HTTPRoute`.

Before destroying `guenivir`, delete the bindings and then the `ClusterTunnel`.
Otherwise the tunnel and its DNS records stay in Cloudflare.

Every private app's Ingress also sets `tailscale.com/tags`, which decides who
may reach it under the tailnet policy, kept in the separate `tailscale-acl`
repository:

- `tag:guenivir-owner`: the tailnet owner alone, such as Flux.
- `tag:guenivir-admin`: tailnet admins, such as Grafana.
- `tag:guenivir-member`: every tailnet member, for shared services.
- `tag:guenivir-user-<name>`: one user's own stack, for that user alone.
- `tag:guenivir-private`: the owner alone, for OpenClaw and 9router until they
  move into the owner's per-user stack.

Tailscale binds a device's tags when it first joins, so the operator doesn't
re-tag a running proxy. After changing the annotation, delete the Ingress and
let Flux recreate it: the operator removes the old device, and the new proxy
joins with the new tag under the same hostname.

## Before deploying production

`guenivir` still needs the following, which depend on its hardware and age key:

- A rule for `k8s/clusters/guenivir/` in `.sops.yaml`, with the cluster's
  public key.
- In `k8s/clusters/guenivir/infrastructure/`, a `load-balancer.yaml`, a fixed
  address for Traefik and the Tailscale `operator-oauth` secret, as on `guenivir-dev`.
- In `k8s/clusters/guenivir/infrastructure/`, the `alertmanager-smtp` secret in
  the `monitoring` namespace, with a Resend API key under `password`, and the
  `alertmanager-config` secret with the whole Alertmanager configuration under
  `alertmanager.yaml`. It is encrypted because it holds a personal address; copy
  it from `guenivir-dev` with `sops`.
- In `k8s/clusters/guenivir/infrastructure/cloudflare-tunnel/tunnel/`, the
  `cloudflare-secrets` secret in the `cloudflare-operator-system` namespace,
  with the API token under `CLOUDFLARE_API_TOKEN`.
- `terraform/backends/guenivir.s3.tfbackend`, with a state bucket of its own. Switch
  between clusters with `tofu init -reconfigure -backend-config=...`, and
  check which one is active before applying.
- A B2 bucket and application key of its own for VolSync, and a
  `VolumeSnapshotClass` for Ceph so backups can use `copyMethod: Snapshot`.
- The control plane's addresses under `kubeEtcd.endpoints` in the
  `victoria-metrics` HelmRelease, as on `guenivir-dev`. etcd's metrics port,
  2381, is plain HTTP on the node's address, so keep it off public networks.
- Signed kubelet certificates. Without them metrics-server can't read metrics.
- A branch or tag of its own to follow. Both clusters follow `main`, so a change
  to `k8s/infrastructure/` would otherwise reach them at the same time.

## Upgrades

- **Talos:** change `talos_version`, then apply with `-parallelism=1` so that
  workers are drained one at a time. Leave `talos_config_contract` alone.
- **Kubernetes:** change `kubernetes_version` and apply.
- **Flux Operator:** change the chart tag in
  `k8s/clusters/<cluster_name>/flux-system/flux-operator.yaml` and push.
- **Cilium:** change the chart tag in `k8s/infrastructure/cilium/source.yaml` and
  push.
- **Rook:** change the version in both `operator.yaml` and `cluster.yaml` under
  `k8s/clusters/guenivir/infrastructure/rook-ceph/`, and match
  `csi-drivers.yaml` to the `ceph-csi-operator` version the operator chart
  depends on.
- **Monitoring:** change the chart tag in
  `k8s/infrastructure/monitoring/source.yaml`. In `release.yaml`, move the
  VictoriaMetrics and VictoriaLogs rule and dashboard URLs to the versions the
  chart lists under `global.versions`, and check the Grafana plugin's version.
- **Flux:** follows the latest 2.x release that Flux Operator supports.

`tofu destroy` is blocked by `prevent_destroy` on the cluster secrets. Remove
that setting from `terraform/talos.tf` to tear the cluster down.
