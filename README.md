# guenivir

A Talos Linux Kubernetes cluster on Proxmox. OpenTofu creates it, and
[Flux Operator](https://fluxoperator.dev) reconciles everything inside it from
this repository.

- `terraform/` creates the VMs, configures Talos, bootstraps Kubernetes and
  installs Flux Operator once.
- `clusters/<cluster_name>/` is what Flux reconciles, including Flux Operator
  itself. `guenivir` is production and `guenivir-dev` is for development.

## Prerequisites

- Proxmox VE 8.4 or later, with the `Import` content type enabled on the image
  datastore (`local` by default).
- A Proxmox API token that can manage VMs, allocate datastore space and
  templates, and use the network bridge. Image downloads also need `Sys.Audit`
  and `Sys.Modify`.
- A free static IP address for each node, reachable from where you run OpenTofu.
- `clusters/` pushed to `main` on GitHub, since Flux pulls from there.

## Create the cluster

Enter the dev shell with `nix develop` or direnv, then set the credentials:

```sh
export PROXMOX_VE_ENDPOINT='https://pve.example:8006/'
export PROXMOX_VE_API_TOKEN='user@realm!token=secret'
export TF_VAR_state_passphrase='at least 16 characters'
```

State is stored locally and encrypted with the passphrase. Back up both: the
state holds the cluster's CA keys, and can't be read without the passphrase.

```sh
cd terraform
cp terraform.tfvars.example terraform.tfvars # then edit it
tofu init
tofu plan -out cluster.tfplan
tofu apply cluster.tfplan
```

Fetch the client credentials. Both files are gitignored:

```sh
(umask 077 && tofu output -raw kubeconfig >../kubeconfig)
(umask 077 && tofu output -raw talosconfig >../talosconfig)
export KUBECONFIG="$PWD/../kubeconfig" TALOSCONFIG="$PWD/../talosconfig"
kubectl get nodes
kubectl -n flux-system get fluxinstance,kustomization
```

## Storage

`guenivir-dev` uses local-path-provisioner, with `local-path` as the default
storage class. Volumes are directories on one worker's system disk, created by
`worker_directory_volumes = ["local-path-provisioner"]`. They are not replicated
and have no enforced size.

`guenivir` uses Rook, which runs Ceph on the workers that set `ceph_disk_gb`.
That adds an empty second disk to the VM. `ceph-block` is the default storage class.

The settings in `clusters/guenivir/rook-ceph/cluster.yaml` are for a single
worker and keep one copy of the data, so losing the disk loses every volume.
With three or more workers, raise the mon count and the pool replica sizes.

## Upgrades

- **Talos:** change `talos_version`, then apply with `-parallelism=1` so that
  workers are drained one at a time. Leave `talos_config_contract` alone.
- **Kubernetes:** change `kubernetes_version` and apply.
- **Flux Operator:** change the chart tag in
  `clusters/<cluster_name>/flux-system/flux-operator.yaml` and push.
- **Rook:** change the version in both `operator.yaml` and `cluster.yaml` under
  `clusters/guenivir/rook-ceph/`, and match `csi-drivers.yaml` to the
  `ceph-csi-operator` version the operator chart depends on.
- **Flux:** follows the latest 2.x release that Flux Operator supports.

`tofu destroy` is blocked by `prevent_destroy` on the cluster secrets. Remove
that setting from `terraform/talos.tf` to tear the cluster down.
