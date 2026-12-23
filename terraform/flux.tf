locals {
  flux_dir = "${path.root}/../k8s/clusters/${var.cluster_name}/flux-system"

  # Bootstrap with the same chart version that Flux then reconciles from Git.
  flux_operator_version = one([
    for resource in yamldecode(file("${local.flux_dir}/flux-operator.yaml")).spec.resources :
    resource.spec.ref.tag if resource.kind == "OCIRepository"
  ])

  # Pods have no network until Cilium runs, so it is installed before Flux.
  cilium     = var.cni == "cilium"
  cilium_dir = "${path.root}/../k8s/infrastructure/cilium"
  cilium_charts = [for dir in local.cilium ? [local.cilium_dir] : [] : {
    name             = "cilium"
    repository       = "quay.io/cilium/charts/cilium"
    version          = yamldecode(file("${dir}/source.yaml")).spec.ref.tag
    namespace        = "kube-system"
    create_namespace = false
    values_yaml      = file("${dir}/values.yaml")
    flux_adoption_check = {
      resource  = "daemonset"
      api_group = "apps"
      name      = "cilium"
      namespace = "kube-system"
    }
  }]
}

# Talos only allows host networking, which the job below needs to install
# Cilium, in privileged namespaces.
resource "kubernetes_namespace_v1" "flux_bootstrap" {
  count      = local.cilium ? 1 : 0
  depends_on = [data.talos_cluster_health.this]

  metadata {
    name = "flux-operator-bootstrap"
    labels = {
      "pod-security.kubernetes.io/enforce" = "privileged"
    }
  }
}

# Installs Flux Operator and the FluxInstance once, then leaves both to Flux.
module "flux_operator_bootstrap" {
  source     = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"
  version    = "0.11.0"
  depends_on = [data.talos_cluster_health.this, kubernetes_namespace_v1.flux_bootstrap]

  revision                   = var.flux_bootstrap_revision
  create_bootstrap_namespace = !local.cilium

  # Covers every node downloading Cilium. The job gives up when this runs out,
  # and has to delete Cilium before it can start over.
  timeout = "30m"

  # Without a CNI or kube-proxy, the job reaches the API server through
  # KubePrism and runs on a node that is not ready yet.
  job = {
    host_network = local.cilium
    env = { for name, value in {
      KUBERNETES_SERVICE_HOST = "localhost"
      KUBERNETES_SERVICE_PORT = "7445"
    } : name => value if local.cilium }
    tolerations = [for key in ["node.kubernetes.io/not-ready"] : {
      key      = key
      operator = "Exists"
    } if local.cilium]
  }

  # The key Flux decrypts *.sops.yaml files with. Only its hash is kept in state.
  managed_resources = {
    secrets_yaml = yamlencode({
      apiVersion = "v1"
      kind       = "Secret"
      metadata = {
        name = "sops-age"
      }
      stringData = {
        "age.agekey" = var.sops_age_key
      }
    })
  }

  gitops_resources = {
    instance_yaml = file("${local.flux_dir}/flux-instance.yaml")
    operator_chart = {
      version     = local.flux_operator_version
      values_yaml = file("${local.flux_dir}/flux-operator-values.yaml")
    }
    prerequisites = {
      charts = local.cilium_charts
    }
  }
}
