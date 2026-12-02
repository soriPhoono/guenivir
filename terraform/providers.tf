# Endpoint and token come from PROXMOX_VE_ENDPOINT and PROXMOX_VE_API_TOKEN.
provider "proxmox" {
  insecure = var.proxmox_insecure
}

provider "talos" {}

locals {
  kubernetes_client = talos_cluster_kubeconfig.this.kubernetes_client_configuration
}

provider "kubernetes" {
  host                   = local.kubernetes_client.host
  cluster_ca_certificate = base64decode(local.kubernetes_client.ca_certificate)
  client_certificate     = base64decode(local.kubernetes_client.client_certificate)
  client_key             = base64decode(local.kubernetes_client.client_key)
}

provider "helm" {
  kubernetes = {
    host                   = local.kubernetes_client.host
    cluster_ca_certificate = base64decode(local.kubernetes_client.ca_certificate)
    client_certificate     = base64decode(local.kubernetes_client.client_certificate)
    client_key             = base64decode(local.kubernetes_client.client_key)
  }
}
