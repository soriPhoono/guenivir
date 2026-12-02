output "kubeconfig" {
  description = "Admin kubeconfig for the cluster."
  value       = talos_cluster_kubeconfig.this.kubeconfig_raw
  sensitive   = true
}

output "talosconfig" {
  description = "Client configuration for talosctl."
  value       = data.talos_client_configuration.this.talos_config
  sensitive   = true
}
