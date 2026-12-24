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
- `nix/modules/image-cache/` is a NixOS VM that caches container images, see
  [Image cache](#image-cache).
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
| `guenivir-dev` | `dev`       | 2 cores, 7 GB | 8 cores, 14 GB |
| `guenivir`     | `prod`      | 4 cores, 8 GB | 8 cores, 16 GB |

### Image cache

A cluster can have a small NixOS VM beside it that keeps a copy of every
container image its nodes pull. It isn't part of the cluster, so it survives
[rebuilding it](#rebuilding-a-cluster), and has the images ready for the new
one. `guenivir-dev` has one, because downloads over its connection can stall.

The VM runs [Distribution](https://distribution.github.io/distribution/) once
for each registry in `nix/modules/image-cache/registries.json`. Talos pulls
through it, and straight from the registry if the VM doesn't answer. Images are
kept for good, on a disk of their own.

To give a cluster one, add its `nixosConfigurations` entry in
`nix/modules/image-cache/default.nix`, with the VM's address, and set
`image_cache` in `terraform.tfvars`. Build the image before applying:

```sh
nix build -o result-image-cache \
  .#nixosConfigurations.guenivir-dev-image-cache.config.system.build.image
```

The image only creates the VM. To change a running one:

```sh
nixos-rebuild switch --flake .#guenivir-dev-image-cache \
  --target-host root@192.168.122.40
```

The cache fills as nodes pull. To fill it ahead of time, such as before a
rebuild, take the images the current cluster uses. This drops a download that
crawls and starts it again:

```sh
nix run .#image-cache-warm -- 192.168.122.40
```

Nothing deletes old images. If the disk fills up, delete the folders in
`/var/lib/image-cache/` on the VM, restart it, and fill it again.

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

An app that reads a Secret or ConfigMap only when it starts, as most do from
environment variables or config files, should name it in an annotation on its
Deployment, so [Reloader](https://github.com/stakater/Reloader) restarts it when
the Secret or ConfigMap changes:

```yaml
metadata:
  annotations:
    secret.reloader.stakater.com/reload: example-secrets
    configmap.reloader.stakater.com/reload: example-config
```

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

Each user gets their own namespace, `user-<user>`, from `k8s/apps/user-stack/`:
a VPS for the user's own containers, which runs the Docker Compose projects in
their `stacks/<user>/` folder. `k8s/clusters/<cluster_name>/apps/users/<user>/`
includes it, sets the namespace, adds the app baseline and the VPS's settings
and secrets. Everything of the user's carries their Tailscale tag,
`tag:guenivir-user-<user>`, so only that user can reach it. The stack also
keeps the user's authentik account, see [authentik](#authentik). To add a user,
copy another user's folder and stacks folder, change the names, create their
secrets, and add the folder to the cluster's `apps/kustomization.yaml`.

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
joins the tailnet if the VPS isn't already on it, writes the values the user's
stacks interpolate to `/etc/vps/stacks.env` (see [Stacks](#stacks)), and
starts the system stack, `system/compose.yaml`:

- [Doco-CD](https://doco.cd) deploys the user's stacks, see [Stacks](#stacks).
- [DockTail](https://docktail.org) publishes the containers labelled for it as
  Tailscale Services, `https://<name>.<tailnet>.ts.net`, served by the VPS's
  own tailscaled and tagged with the user's tag.

Its output is in the VM's serial console log:

```sh
kubectl logs -n user-<user> -l app.kubernetes.io/name=vps -c guest-console-log
```

The user's folder holds the settings:

- `vps-config.yaml`, the `vps-config` ConfigMap: the user's login name, the
  VPS's hostname, the user's tag and, under `stacks`, the user's stacks folder.
  An optional `stacks-ref` makes Doco-CD follow another git reference than
  `refs/heads/main`, to try a branch.
- `vps-secrets.sops.yaml`, the `vps-secrets` Secret, edited with `sops`:
  - `oauth-client-id` and `oauth-client-secret`: a Tailscale OAuth client,
    created in the admin console under Settings, Trust credentials, with only
    the tag `tag:guenivir-user-<user>` and the scopes Keys: Auth Keys (write),
    General: Services (write) and Devices: Core (write). The VPS joins the
    tailnet with it, and DockTail manages the user's services with it. It can
    only touch devices and services with that tag, and since it never expires,
    a rebuilt VPS rejoins on its own.
  - `age-key`: the VPS's own age private key, from `age-keygen`, with which
    Doco-CD decrypts the user's stack secrets. Its public key goes in the
    user's rule in `.sops.yaml`.

The tailnet policy in `tailscale-acl` must grant the user `tcp:22`, `tcp:80`
and `tcp:443` on their tag, an `ssh` rule to log in as their user, and an
auto-approver that lets the tag approve services with the same tag. A changed
ConfigMap or Secret reaches the VPS when it restarts, with
`virtctl restart vps -n user-<user>`. Deleting the VM deletes its disk too,
which the nightly backup can restore, see [VPS backups](#vps-backups). A
rebuilt VPS joins the tailnet as a new device, so delete the old one in the
admin console first, or the new one gets a `-1` suffix.

### VPS backups

`k8s/apps/user-stack/vps/backup.yaml` backs up each VPS's whole disk every
night. local-path can't snapshot a volume, and reading the disk while the VM
writes to it would mix moments, so it works in two steps:

1. At 03:00 the `vps-backup` CronJob freezes the VM's filesystems through its
   guest agent, copies the disk image onto the `vps-backup` volume as
   `disk.img`, and thaws them. On the nodes' XFS the copy is a reflink, so it
   takes seconds and only uses space as the disk changes. If a step fails,
   KubeVirt thaws the VM after 10 minutes.
2. At 04:00 VolSync backs that copy up with restic, keeping 7 daily, 4 weekly
   and 3 monthly backups.

If the copy fails, `VPSDiskCopyFailed` is emailed, and if none has succeeded
for a day, `VPSDiskCopyStale`. `KubeVirtGuestAgentDisconnected` warns when a
VPS's guest agent, which the freeze needs, is down, and `KubeVirtVMNotRunning`
when a VPS has stopped.

The user's `vps-restic.sops.yaml` holds the restic repository, under
`user-<user>/vps` in the cluster's bucket, its password, and a B2 application
key limited to the bucket and the prefix `user-<user>/`, so it can't reach
other backups. To restore the disk, stop the VPS, restore the backup into
`vps-backup` with a `ReplicationDestination` (see
[Backing up a volume](#backing-up-a-volume)), and copy it back as the qemu
user:

```sh
virtctl stop vps -n user-<user>
# Apply the ReplicationDestination for vps-backup and wait for it to finish,
# then run a pod as uid 107 that mounts vps-backup and vps-root and runs:
cp --sparse=always /backup/disk.img /vps/disk.img
virtctl start vps -n user-<user>
```

### Stacks

`stacks/<user>/` holds a user's Docker Compose projects, one per
subdirectory, which Doco-CD on their VPS deploys. It checks the repository
every minute, starts or updates each project whose files changed, and removes
a project whose folder is deleted, keeping its volumes. `.doco-cd.yaml` in the
folder sets this up; see Doco-CD's documentation for its other settings.
Users change their folder through pull requests. Files a project mounts, such
as configs and secrets, live beside its `compose.yaml`.

The same folder deploys to the user's VPS in every cluster, so whatever
differs between those VPSes comes from the VPS. Its `.doco-cd.yaml` reads
`/etc/vps/stacks.env`, which the VPS writes on every boot, for the compose
files to interpolate:

- `SERVICE_SUFFIX`: the VPS's hostname without `vps-`, such as `sphoono-dev`.
  Tailscale Service names must be unique on the tailnet, so they end with it.
- `TAILNET_DOMAIN`: the tailnet's domain, `<tailnet>.ts.net`, under which
  those services are reached.

Secrets go in SOPS-encrypted files such as `secrets.sops.env`, which a project
reads with `env_file`, or `*.sops.pem` and the like, which it mounts as compose
secrets. The user's rule in `.sops.yaml` encrypts everything in their folder to
their VPS's key and the cluster's, so Doco-CD decrypts the files on the VPS and
no other user's VPS can read them:

```sh
secretspec run -- sops stacks/<user>/<project>/secrets.sops.env
```

A web UI goes on the tailnet with DockTail's labels on its container:

```yaml
labels:
  docktail.service.enable: "true"
  docktail.service.name: <app>-${SERVICE_SUFFIX:?} # unique on the tailnet
  docktail.service.port: "<container port>"
  docktail.service.service-port: "443" # HTTPS, with Tailscale's certificate
  docktail.service.network: <the container's network>
```

A new user needs a folder with a `.doco-cd.yaml` that reads
`/etc/vps/stacks.env`, a rule in `.sops.yaml`, and `stacks` in their
`vps-config`.

### Volume backups

Each user chooses which Docker volumes on their VPS are backed up, in
`stacks/<user>/backrest/config.json`.
[Backrest](https://garethgeorge.github.io/backrest/) backs those up with
restic, encrypted, to the cluster's B2 bucket under
`user-<user>/volumes/<suffix>`. Leave out what can be downloaded or rebuilt: a
restore counts towards B2's daily download cap.

To back up another volume, copy a plan in `config.json` and change:

- `id`, the plan's name;
- `paths`, `/var/lib/docker/volumes/<project>_<volume>/_data`. `docker volume ls`
  on the VPS lists them;
- `excludes`, the folders in it to leave out;
- `containers` in both hooks, those that write to the volume, by the name
  `docker ps` shows. They are paused while it is read, usually for seconds, so
  that a database is copied at one moment. If they can't be paused, the backup
  fails.

  Doco-CD doesn't restart unhealthy containers (`reconciliation: false` in
  `stacks/<user>/.doco-cd.yaml`): Docker reports a container as unhealthy
  after an unpause until its next health check passes.

Backups run at 18:00 UTC. A run missed because the VPS was off happens when it
next starts. Prune and check run monthly.

If a backup, prune or check fails, or a backup misses files, Backrest emails the
user. The hook under `repos` covers every plan. To be told another way, such as
through Matrix or ntfy, use a different
[Shoutrrr](https://shoutrrr.nickfedor.com) URL as `NOTIFY_URL` and in the hook,
whose `&subject=` part is for email. Nothing is sent if Backrest itself isn't
running; `KubeVirtVMNotRunning` covers a stopped VPS.

The dashboard, `https://backrest-<suffix>.<tailnet>.ts.net`, shows every run,
starts backups and restores them, but its settings are read-only, as they come
from Git. To restore a volume, pick a snapshot in the dashboard,
restore its `_data` folder to `/restores/<name>`, and then, on the VPS:

```sh
docker pause vps-system-doco-cd-1 # or it starts the container again mid-copy
docker stop <container>
docker run --rm -v backrest_restores:/from:ro -v <project>_<volume>:/to \
  debian:trixie-slim \
  sh -c 'find /to -mindepth 1 -delete && cp -a /from/<name>/_data/. /to/'
docker start <container>
docker unpause vps-system-doco-cd-1
```

For OpenClaw's `openclaw_home`, stop `openclaw-token-server-1` and
`openclaw-gateway-1`, and start them again in the opposite order. The backup
leaves out the plugins, so the gateway installs them again as it starts, which
needs a few minutes. For 9router's `9router_data`, also run
`docker restart 9router-headroom-1` afterwards: Headroom shares 9router's
network, which is new once 9router starts again.

`secrets.sops.env` holds:

```sh
REPOSITORY=s3:https://s3.<region>.backblazeb2.com/<bucket>/user-<user>/volumes
RESTIC_PASSWORD=<random; without it the backups can't be read>
AWS_ACCESS_KEY_ID=<B2 keyID, limited to the bucket and the prefix user-<user>/>
AWS_SECRET_ACCESS_KEY=<B2 applicationKey>
DASHBOARD_PASSWORD=<random, to look up; Backrest only uses the next one>
DASHBOARD_PASSWORD_BCRYPT=<its bcrypt hash, base64-encoded>
NOTIFY_URL=smtp://resend:<key>@smtp.resend.com:587/?fromaddress=<sender>&fromname=Guenivir%20backups&toaddresses=<recipient>&requirestarttls=yes
```

The key in `NOTIFY_URL` is a Resend API key of the user's own, which can only
send, and only from the cluster's domain.

Compose would expand the `$` signs in a plain hash. Make the encoded one with:

```sh
printf %s "$password" | mkpasswd -m bcrypt -s | tr -d '\n' | base64 -w0
```

### OpenClaw

`stacks/sphoono/openclaw/` runs [OpenClaw](https://docs.openclaw.ai) as a
software factory: its agents clone the repositories its GitHub App is installed
on, work on branches and open pull requests as the App's bot. Its Control UI is
at `https://openclaw-<suffix>.<tailnet>.ts.net`, and its only model provider
is the user's 9router. `secrets.sops.env` holds:

```sh
OPENCLAW_GATEWAY_TOKEN=<openssl rand -hex 32>
NINEROUTER_API_KEY=<the same value as in 9router's secrets.sops.env>
MEM0_API_KEY=<a Mem0 platform API key>
GIT_AUTHOR_NAME=<app slug>[bot]
GIT_COMMITTER_NAME=<app slug>[bot]
GIT_AUTHOR_EMAIL=<bot user id>+<app slug>[bot]@users.noreply.github.com
GIT_COMMITTER_EMAIL=<bot user id>+<app slug>[bot]@users.noreply.github.com
```

The agents act on GitHub as a GitHub App. Create one under your account's
developer settings with no webhook, Contents and Pull requests set to read and
write, and installation limited to your account. Install it on the
repositories the factory may work on, and generate a private key. Its bot's
email is `<bot user id>+<app slug>[bot]@users.noreply.github.com`, where the id
comes from `https://api.github.com/users/<app slug>[bot]`. `github-app.sops.env`
holds `GITHUB_APP_ID` and `GITHUB_APP_INSTALLATION_ID` (from the
installation's URL), and `github-app.sops.pem` the private key.

Only the `token-server` container mounts the private key. It serves
installation tokens, which expire within the hour, on `127.0.0.1:18790` in the
gateway's network namespace; `git` and the agents fetch them with
`github-token`, so the agents' shell never sees the key.

`openclaw.json` and `AGENTS.md` only seed the `home` volume on first start.
After that, the copies on the volume are what OpenClaw uses, so changes made
in the Control UI survive restarts. To reseed one after editing it here, delete
it on the VPS and restart the gateway, whose `start.sh` seeds a missing file:

```sh
docker exec openclaw-gateway-1 rm /home/node/.openclaw/openclaw.json
docker restart openclaw-gateway-1
```

Agents remember through the `openclaw-mem0` plugin, in Mem0's platform mode
under the user `openclaw-foundry`. `openclaw.json` configures it, and the
gateway's `start.sh` installs it from the official npm package, which carries
build provenance, whenever the volume lacks the version in
`MEM0_PLUGIN_VERSION`. It does so before the gateway starts, in the same
container, since OpenClaw refuses commands from other containers while a
gateway holds the volume. Its `--accept-capabilities` consents to the plugin's
process-wide patches, which OpenClaw asks for before installing it. Installing
also points `plugins.slots.memory` at it; the seeded config leaves that out,
since a slot naming a plugin that isn't installed stops the gateway from
starting. Its config grants it conversation access, which OpenClaw requires
before a third-party plugin may recall or capture memories around each turn.

### 9router

`stacks/sphoono/9router/` runs [9router](https://github.com/decolua/9router),
an OpenAI-compatible router in front of the model providers and subscriptions
configured in its dashboard, at `https://9router-<suffix>.<tailnet>.ts.net`.
The user's other stacks reach its API at `http://9router:20128/v1` by joining
the external `inference` network, and every call needs one of its API keys.
[Headroom](https://github.com/headroomlabs-ai/headroom) shares 9router's
network namespace and compresses requests on the way, through
`http://127.0.0.1:8787`; its compression endpoint only answers callers on
loopback. `secrets.sops.env` holds:

```sh
JWT_SECRET=<random>
API_KEY_SECRET=<random>
MACHINE_ID_SALT=<random>
INITIAL_PASSWORD=<first dashboard login only>
NINEROUTER_API_KEY=sk-<random>
```

Set all three random values: 9router's defaults are public strings, which
would let anyone forge its API keys or sessions.

The one-off `seed` container sets up a fresh 9router once it is healthy. It
registers `NINEROUTER_API_KEY` as an API key, the one the user's other stacks
call 9router with, turns on the Token Saver's Headroom, Caveman (terse output)
and Ponytail (minimal code), and REA allow, which swaps Claude Code's
security-policy paragraph for reverse-engineering guidance, and creates the
`factory-coding` combo
from the OpenCode free models that can call tools, as OpenCode Zen lists them
at that moment. These need no provider or login. 9router creates API keys with
random values, so `seed.mjs` adds the key by exporting the database, adding it
and importing the result. It skips a 9router that already has an API key or
whose dashboard password was changed, so the user's own providers, combos and
keys, set up in the dashboard, are never overwritten. To seed again, delete
the `data` volume.

### Matrix

`k8s/apps/matrix/` runs a [Synapse](https://github.com/element-hq/synapse)
homeserver that every tailnet member shares, at `matrix-dev` on `guenivir-dev`,
with the permanent server name `matrix-dev.cryptic-coders.net`. It is also the
bus the agents talk over: each agent gets a bot account.
People sign in through authentik, which makes their Matrix account on first
sign-in, named after their authentik username, see
[Signing in to apps](#signing-in-to-apps). Registration is closed; create bot
accounts with the shared secret:

```sh
kubectl -n matrix exec -it deploy/synapse -- register_new_matrix_user \
  -c /secrets/secrets.yaml -u <name> http://localhost:8008
```

Its PostgreSQL runs on [CloudNativePG](https://cloudnative-pg.io), whose Barman
Cloud plugin archives WAL continuously and takes nightly base backups to B2,
kept for 14 days. Each cluster supplies, in `k8s/clusters/<cluster_name>/apps/matrix/`:

- `cluster.yaml` with the `server_name`;
- `synapse-secrets`, whose `secrets.yaml` holds `public_baseurl`, the
  `registration_shared_secret`, `macaroon_secret_key` and `form_secret`, and
  `oidc_providers`, the sign-in through authentik with its client secret;
- `synapse-db-b2` with the B2 key for the database's backups, and
  `synapse-restic` for the signing key and media volume.

Dev doesn't federate. Production will, through its Cloudflare tunnel, which
should publish only `/_matrix/federation`, `/_matrix/key` and `/.well-known`.

### authentik

`k8s/apps/authentik/` runs [authentik](https://goauthentik.io), the single
sign-on for the cluster's people and apps. Every tailnet member can reach all
of it at `auth-dev` on `guenivir-dev`; authentik decides who is an admin. The
internet reaches only what signing in, password recovery and OIDC need, at
`auth-dev.cryptic-coders.net` (`auth.cryptic-coders.net` on `guenivir`): the
flow pages and their API, `/application/o/` and static files, see
`public.yaml`. Anyone who lands on `/` or the user interface there, as people do
after choosing their password, gets a page saying they're signed in. Apps sign
in through the public hostname, which their pods reach like any other site.

It keeps all its state, cache and task queue included, in a CloudNativePG
database backed up like Synapse's. Uploaded files aren't kept across restarts,
so give applications icons by URL.

Each cluster supplies, in `k8s/clusters/<cluster_name>/apps/authentik/`:

- `authentik-secrets`, whose keys are environment variables:
  `AUTHENTIK_SECRET_KEY`, the `akadmin` user's `AUTHENTIK_BOOTSTRAP_PASSWORD`
  and `AUTHENTIK_BOOTSTRAP_EMAIL`, the Resend API key as
  `AUTHENTIK_EMAIL__PASSWORD`, the sender as `AUTHENTIK_EMAIL__FROM`, and the
  provisioner's token as `GUENIVIR_PROVISIONER_TOKEN`, see [Users](#users);
- `authentik-db-b2` with the B2 key for the database's backups.

The URL people reach authentik at is `authentik.web.base_url` in the HelmRelease,
set per cluster. After every install and upgrade, the `authentik-post-deploy`
Job copies it into authentik's own settings, which authentik only does when they
have none, along with the embedded outpost's host. The Job then waits for every
blueprint in `blueprints/` to be applied, having authentik retry those that
failed because one they need wasn't there yet. If it fails, so does the upgrade.

The bootstrap values take effect only on the first start. Sign in as `akadmin`
with the password from:

```sh
secretspec run -- sops -d k8s/clusters/guenivir-dev/apps/authentik/authentik-secrets.sops.yaml
```

Never change `AUTHENTIK_SECRET_KEY` once set: it signs sessions and encrypts
stored secrets.

`k8s/apps/authentik/blueprints/` is what every cluster's authentik shares,
applied by authentik itself: the `members` and `guests` groups, password
recovery by email ("Forgot password?" on the sign-in page), the setup email,
and the `guenivir-provisioner` service account. Admins belong to authentik's
own `authentik Admins` group. `recovery.yaml` is authentik's example recovery
flow, copied; compare it with the image's
`/blueprints/example/flows-recovery-email-verification.yaml` when upgrading.

The setup and password reset emails use Guenivir's own templates, in
`k8s/apps/authentik/email-templates/`, mounted at `/templates`, where authentik
finds custom templates by file name. Each `.html` has a `.txt` beside it for
mail clients without HTML. authentik reads them only at start, so Reloader
restarts it when they change, as it does for `authentik-secrets`.

#### Users

Each user's stack declares their account. Their folder,
`k8s/clusters/<cluster_name>/apps/users/<user>/`, has:

- `authentik-user.yaml`, a ConfigMap with the `username` and the comma-separated
  `groups`, such as `members` or `members,authentik Admins`. The account's
  groups are exactly these; groups added by hand are removed.
- `authentik-user.sops.yaml`, a Secret with the display `name` and `email`.
- `../common`, which brings the `authentik-provisioner` Secret: the
  provisioner's API `token` and authentik's `url`. It's one file for every user;
  the token must match `GUENIVIR_PROVISIONER_TOKEN` in `authentik-secrets`.

The stack's `authentik-user` CronJob runs every 15 minutes. It writes the
user's blueprint, `user-<user>`, into authentik, which applies it when it
changes; it appears under Customization > Blueprints. A user who has never
signed in then gets an email, once, with a link to choose a password, valid for
3 days. After that, "Forgot password?" sends a new one. To send the setup
email again, delete the `guenivir/setup-email-sent` attribute from the user in
authentik.

The provisioner can write blueprints, which can change anything in authentik,
so treat its token like an admin password. Removing a user's folder leaves
their authentik account; deactivate it in authentik. Guests and family without
a stack are added by hand in authentik.

#### Signing in to apps

Apps sign in through authentik's public hostname with OIDC. Each has a blueprint,
`k8s/apps/authentik/blueprints/app-<app>.yaml`, with its provider, application
and the groups allowed in. Its URL and client secret come from
`authentik-secrets` as `GUENIVIR_<APP>_URL` and `GUENIVIR_<APP>_CLIENT_SECRET`,
and the app's own Secret repeats the client secret.

- **Grafana**: only `authentik Admins`, who become Grafana server admins.
  `k8s/clusters/<cluster_name>/infrastructure/grafana-oidc.sops.yaml` holds
  `GF_SERVER_ROOT_URL` and `GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET`, and the
  `victoria-metrics` HelmRelease sets `grafana.env.AUTHENTIK_URL` per cluster.
  The local `admin` login stays, for when authentik is down.
- **Matrix**: `members` and `authentik Admins`. The provider is
  `oidc_providers` in `synapse-secrets`, since Synapse can't read its client
  secret from a file, with the cluster's public authentik as its issuer.
- **Flux web UI**: only `authentik Admins`, who get Flux Operator's
  `flux-web-admin` role through `flux-web-rbac.yaml`; Flux acts as the signed-in
  person. `k8s/clusters/<cluster_name>/flux-system/flux-web-config.sops.yaml`
  holds the UI's whole configuration, URL and client secret included, and
  `flux-operator-values.yaml` points `web.configSecretName` at it.

## Publishing apps

A private app gets an Ingress with the class `tailscale`.

A public app gets a `TunnelBinding` next to its Service, which also creates its
DNS record. Each cluster has its own Cloudflare tunnel, `guenivir` and
`guenivir-dev`, in `k8s/clusters/<cluster_name>/infrastructure/cloudflare-tunnel/`,
so a shared app patches `tunnelRef` and `fqdn` per cluster:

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

To publish only some paths, route through Traefik as authentik does in
`k8s/apps/authentik/public.yaml`: Traefik trusts the `X-Forwarded-*` headers
cloudflared sets, so apps see the original `https` scheme.

Before destroying a cluster, remove its tunnel, see
[Rebuilding a cluster](#rebuilding-a-cluster).

Every private app's Ingress also sets `tailscale.com/tags`, which decides who
may reach it under the tailnet policy, kept in the separate `tailscale-acl`
repository:

- `tag:guenivir-owner`: the tailnet owner alone, such as Flux.
- `tag:guenivir-admin`: tailnet admins, such as Grafana.
- `tag:guenivir-member`: every tailnet member, for shared services.
- `tag:guenivir-user-<name>`: one user's own stack, for that user alone.

Tailscale binds a device's tags when it first joins, so the operator doesn't
re-tag a running proxy. After changing the annotation, delete the Ingress and
let Flux recreate it: the operator removes the old device, and the new proxy
joins with the new tag under the same hostname.

### Behind authentik

An app with no login of its own goes behind authentik's forward auth: Traefik
asks authentik, for every request, whether the person may in, and sends them to
sign in first. Prefer OIDC when the app supports it, as Grafana does. The path
is tailnet, Tailscale proxy, Traefik, app. A Tailscale Ingress only reaches
Services in its own namespace, so the app's Ingress lives in `traefik`:

- `k8s/apps/<app>/tailnet/`, with `namespace: traefik`, holds the Tailscale
  Ingress, whose backend is the `traefik` Service's `web` port. List it in
  `k8s/apps/kustomization.yaml` after the app, and patch its hostname per
  cluster like any Tailscale Ingress.
- The app's own namespace holds a Traefik `IngressRoute`. It matches the
  tailnet hostname by pattern, so the tailnet's name stays out of Git, and
  sends authentik's callback path to authentik:

  ```yaml
  apiVersion: traefik.io/v1alpha1
  kind: IngressRoute
  metadata:
    name: example
  spec:
    entryPoints: [web]
    routes:
      - match: HostRegexp(`^example(-dev)?\..+\.ts\.net$`) && PathPrefix(`/outpost.goauthentik.io/`)
        priority: 100
        services:
          - name: authentik-server
            namespace: authentik
            port: 80
      - match: HostRegexp(`^example(-dev)?\..+\.ts\.net$`)
        middlewares:
          - name: forward-auth
            namespace: authentik
        services:
          - name: example
            port: 80
  ```

- A NetworkPolicy lets the `traefik` namespace reach the app's port.
- `k8s/apps/authentik/blueprints/app-<app>.yaml` defines a proxy provider with
  `mode: forward_single` and `external_host: !Env GUENIVIR_<APP>_URL`, the
  application, and the groups allowed in, as the OIDC apps' blueprints do.
  authentik fills in the provider's OAuth settings itself. Add the URL to
  `authentik-secrets`, and the provider to `blueprints/forward-auth.yaml`,
  which lists every provider the embedded outpost serves.

The app receives the person in `X-authentik-username`, `X-authentik-groups`,
`X-authentik-email` and the other headers listed in
`k8s/apps/authentik/forward-auth.yaml`.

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
- In `k8s/clusters/guenivir/apps/`, Matrix's and authentik's secrets,
  hostnames and database backups, as on `guenivir-dev`. Generate a new
  `AUTHENTIK_SECRET_KEY`, bootstrap password, provisioner token and client
  secrets rather than copying dev's. Signing in to apps also needs
  `grafana-oidc` in `infrastructure/`, `flux-web-config` and `flux-web-rbac.yaml`
  in `flux-system/`, and Synapse's `oidc_providers`, each pointing at
  `auth.cryptic-coders.net`.
- A dead man's switch for Alertmanager: route the always-firing `Watchdog`
  alert to an outside heartbeat service, which warns when it stops arriving.
  `guenivir-dev` sends it nowhere, so a broken alerting pipeline is silent.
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

## Rebuilding a cluster

A cluster's names in Tailscale, its Cloudflare tunnel and its database archives
in B2 outlive its VMs, and a new cluster can't reuse them while the old ones
exist. So before destroying the VMs:

1. Back up what Git can't restore, such as each [VPS's disk](#vps-backups).
   Fill the [image cache](#image-cache) too, while the old cluster can still say
   which images it uses.
2. Suspend Flux, so it doesn't put back what you delete:

   ```sh
   flux suspend kustomization --all
   ```

3. Delete the `TunnelBinding`s, then the `ClusterTunnel`. Otherwise the tunnel
   and its DNS records stay in Cloudflare.
4. Delete every Ingress with the class `tailscale`; the operator removes their
   devices.
5. Delete each database's folder under `cnpg/` in the cluster's B2 bucket, or
   change its `serverName`: CloudNativePG doesn't archive a new database into a
   folder that has an archive.

Destroy the VMs, which keeps the cluster's secrets:

```sh
cd terraform
secretspec run -- tofu destroy -target=proxmox_virtual_environment_vm.node
```

In the Tailscale admin console, remove the devices of each VPS and of the
operator. A device left behind, even a logged-out one, gives its replacement a
`-1` suffix. Then create the cluster again:

```sh
secretspec run -- tofu apply
```

Fetch the client credentials again, as in
[Create the cluster](#create-the-cluster). Flux deploys the rest, and each user
gets a new setup email.

`tofu destroy` without `-target` is blocked by `prevent_destroy` on the cluster
secrets. Remove that setting from `terraform/talos.tf` to remove a cluster for
good.
