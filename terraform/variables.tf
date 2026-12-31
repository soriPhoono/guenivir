variable "state_passphrase" {
  description = "Passphrase that encrypts state and plan files, at least 16 characters. Set it with TF_VAR_state_passphrase."
  type        = string
  sensitive   = true
}

variable "sops_age_key" {
  description = "The cluster's age private key, which Flux uses to decrypt secrets in Git. Set it with TF_VAR_sops_age_key."
  type        = string
  sensitive   = true

  validation {
    condition     = startswith(var.sops_age_key, "AGE-SECRET-KEY-")
    error_message = "Must be only the AGE-SECRET-KEY-... line of the key file."
  }
}

variable "cluster_name" {
  description = "Cluster name, and the directory under k8s/clusters/ that Flux reconciles."
  type        = string
  default     = "guenivir"
}

# --- Versions

variable "talos_version" {
  description = "Talos version to run. Changing it upgrades the nodes in place."
  type        = string
  # renovate: datasource=github-releases depName=siderolabs/talos
  default = "v1.15.0"
}

variable "talos_config_contract" {
  description = "Talos version the cluster was created with. Do not bump this on upgrades."
  type        = string
  default     = "v1.14"
}

variable "kubernetes_version" {
  description = "Kubernetes version to run. Changing it runs Talos's upgrade-k8s procedure."
  type        = string
  # renovate: datasource=github-releases depName=kubernetes/kubernetes
  default = "v1.37.4"
}

# --- Proxmox

variable "proxmox_insecure" {
  description = "Skip TLS verification, for a Proxmox host with its default self-signed certificate."
  type        = bool
  default     = false
}

variable "image_datastore" {
  description = "Datastore for the Talos disk image. It must allow the Import content type."
  type        = string
  default     = "local"
}

variable "vm_datastore" {
  description = "Datastore for VM disks."
  type        = string
  default     = "local-lvm"
}

variable "network_bridge" {
  description = "Proxmox bridge the nodes attach to."
  type        = string
  default     = "vmbr0"
}

# --- Nodes

variable "environment" {
  description = "Sets the CPU and memory of the nodes: dev or prod. The SecretSpec profile sets it with TF_VAR_environment."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Must be dev or prod."
  }
}

variable "network" {
  description = "Network the nodes' static addresses belong to."
  type = object({
    prefix_length = number
    gateway       = string
    dns_servers   = list(string)
  })
}

variable "control_plane" {
  description = "The control plane node. Its address is also the Kubernetes API endpoint."
  type = object({
    host      = string # Proxmox node to run on
    ip        = string
    cores     = optional(number) # Defaults to the environment's size
    memory_mb = optional(number) # Defaults to the environment's size
    disk_gb   = optional(number, 32)
  })
}

variable "workers" {
  description = "Worker nodes, keyed by a short name that is appended to the cluster name."
  type = map(object({
    host      = string # Proxmox node to run on
    ip        = string
    cores     = optional(number) # Defaults to the environment's size
    memory_mb = optional(number) # Defaults to the environment's size
    disk_gb   = optional(number, 64)

    # Size of an extra, empty disk for Ceph. Leave unset for no Ceph storage.
    ceph_disk_gb = optional(number)
  }))

  validation {
    condition     = length(var.workers) > 0
    error_message = "At least one worker is required: the control plane does not run workloads."
  }
}

variable "worker_directory_volumes" {
  description = "Talos user volumes to create on every worker, as directories under /var/mnt on the system disk."
  type        = set(string)
  default     = []
}

variable "image_cache" {
  description = "The image cache VM the nodes pull through. Leave unset for none."
  type = object({
    host      = string                                                            # Proxmox node to run on
    ip        = string                                                            # As in its NixOS configuration
    image     = optional(string, "result-image-cache/guenivir-image-cache.qcow2") # From the repository's root
    memory_mb = optional(number, 1024)
    disk_gb   = optional(number, 60) # For the cached images
  })
  default = null
}

variable "cni" {
  description = "Pod network: Talos's built-in flannel, or cilium, which also replaces kube-proxy. Choose it when creating the cluster."
  type        = string
  default     = "flannel"

  validation {
    condition     = contains(["flannel", "cilium"], var.cni)
    error_message = "Must be flannel or cilium."
  }
}

# --- Flux

variable "flux_bootstrap_revision" {
  description = "Bump to run the Flux bootstrap job again."
  type        = number
  default     = 1
}
