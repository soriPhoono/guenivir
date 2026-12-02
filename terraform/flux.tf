locals {
  flux_dir = "${path.root}/../clusters/${var.cluster_name}/flux-system"

  # Bootstrap with the same chart version that Flux then reconciles from Git.
  flux_operator_version = one([
    for resource in yamldecode(file("${local.flux_dir}/flux-operator.yaml")).spec.resources :
    resource.spec.ref.tag if resource.kind == "OCIRepository"
  ])
}

# Installs Flux Operator and the FluxInstance once, then leaves both to Flux.
module "flux_operator_bootstrap" {
  source     = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"
  version    = "0.10.0"
  depends_on = [data.talos_cluster_health.this]

  revision = var.flux_bootstrap_revision

  gitops_resources = {
    instance_yaml = file("${local.flux_dir}/flux-instance.yaml")
    operator_chart = {
      version     = local.flux_operator_version
      values_yaml = file("${local.flux_dir}/flux-operator-values.yaml")
    }
  }
}
