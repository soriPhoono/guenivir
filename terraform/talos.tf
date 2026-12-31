locals {
  cluster_endpoint = "https://${var.control_plane.ip}:6443"
  worker_ips       = [for worker in var.workers : worker.ip]
  installer_image  = data.talos_image_factory_urls.this.urls.installer

  # Cilium takes the place of both.
  no_default_cni = [
    { apiVersion = "v1alpha1", kind = "KubeFlannelCNIConfig", "$patch" = "delete" },
    { apiVersion = "v1alpha1", kind = "KubeProxyConfig", enabled = false },
  ]

  # Serve the control plane's metrics on the node's address, so that vmagent can
  # scrape them. The controller manager and scheduler still require a token;
  # etcd's metrics port serves only metrics, over plain HTTP.
  control_plane_metrics = [
    { apiVersion = "v1alpha1", kind = "KubeControllerManagerConfig", extraArgs = { "bind-address" = "0.0.0.0" } },
    { apiVersion = "v1alpha1", kind = "KubeSchedulerConfig", extraArgs = { "bind-address" = "0.0.0.0" } },
    { cluster = { etcd = { extraArgs = { "listen-metrics-urls" = "http://0.0.0.0:2381" } } } },
  ]
}

resource "talos_machine_secrets" "this" {
  talos_version = var.talos_config_contract

  lifecycle {
    prevent_destroy = true
  }
}

data "talos_machine_configuration" "node" {
  for_each = local.nodes

  cluster_name       = var.cluster_name
  cluster_endpoint   = local.cluster_endpoint
  machine_type       = each.value.role
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_config_contract
  kubernetes_version = var.kubernetes_version

  config_patches = concat([
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "UnattendedInstallConfig"
      installer = {
        image = local.installer_image
      }
      provisioning = {
        diskSelector = {
          match = "disk.dev_path == \"/dev/sda\""
        }
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "HostnameConfig"
      auto       = "off"
      hostname   = each.key
    }),
    ], [
    for name in each.value.role == "worker" ? var.worker_directory_volumes : [] : yamlencode({
      apiVersion = "v1alpha1"
      kind       = "UserVolumeConfig"
      name       = name
      volumeType = "directory"
    })
    ], [
    # Pull through the image cache, or straight from the registry when the
    # cache doesn't answer.
    for registry, cache in var.image_cache == null ? {} : local.image_cache_registries : yamlencode({
      apiVersion = "v1alpha1"
      kind       = "RegistryMirrorConfig"
      name       = registry
      endpoints  = [{ url = "http://${var.image_cache.ip}:${cache.port}" }]
    })
    ], [
    for patch in local.no_default_cni : yamlencode(patch) if each.value.role == "controlplane" && var.cni == "cilium"
    ], [
    for patch in local.control_plane_metrics : yamlencode(patch) if each.value.role == "controlplane"
  ])
}

# Used to drain a node before a Talos upgrade reboots it.
ephemeral "talos_cluster_kubeconfig" "drain" {
  cluster_name    = var.cluster_name
  endpoint        = local.cluster_endpoint
  machine_secrets = talos_machine_secrets.this.machine_secrets
}

resource "talos_machine" "control_plane" {
  depends_on = [proxmox_virtual_environment_vm.node]

  node                  = var.control_plane.ip
  client_configuration  = talos_machine_secrets.this.client_configuration
  machine_configuration = data.talos_machine_configuration.node["${var.cluster_name}-cp"].machine_configuration
  image                 = local.installer_image
  kubeconfig_wo         = ephemeral.talos_cluster_kubeconfig.drain.kubeconfig_raw

  # Dev has one control plane and one worker with node-local storage; neither
  # can be fully drained. Accept maintenance downtime there, not in production.
  drain_on_upgrade                = var.environment != "dev"
  ignore_kubernetes_upgrade_drift = true
}

resource "talos_cluster" "this" {
  depends_on = [talos_machine.control_plane]

  node                 = var.control_plane.ip
  client_configuration = talos_machine_secrets.this.client_configuration
  kubernetes_version   = var.kubernetes_version
}

# Workers follow the control plane, so a Talos upgrade reaches it first.
resource "talos_machine" "worker" {
  for_each   = var.workers
  depends_on = [proxmox_virtual_environment_vm.node, talos_cluster.this]

  node                  = each.value.ip
  client_configuration  = talos_machine_secrets.this.client_configuration
  machine_configuration = data.talos_machine_configuration.node["${var.cluster_name}-${each.key}"].machine_configuration
  image                 = local.installer_image
  kubeconfig_wo         = ephemeral.talos_cluster_kubeconfig.drain.kubeconfig_raw

  # Dev has one control plane and one worker with node-local storage; neither
  # can be fully drained. Accept maintenance downtime there, not in production.
  drain_on_upgrade                = var.environment != "dev"
  ignore_kubernetes_upgrade_drift = true
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on = [talos_cluster.this]

  node                 = var.control_plane.ip
  client_configuration = talos_machine_secrets.this.client_configuration
}

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = [var.control_plane.ip]
  nodes                = concat([var.control_plane.ip], local.worker_ips)
}

data "talos_cluster_health" "this" {
  depends_on = [talos_cluster.this, talos_machine.worker]

  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = [var.control_plane.ip]
  control_plane_nodes  = [var.control_plane.ip]
  worker_nodes         = local.worker_ips
}
