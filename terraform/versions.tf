terraform {
  required_version = ">= 1.11"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.127.0"
    }
    talos = {
      source  = "siderolabs/talos"
      version = "= 0.13.0-beta.1"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.3"
    }
  }

  # State lives in Backblaze B2, through its S3 API. Each cluster's bucket, key
  # and endpoint are in backends/<cluster_name>.s3.tfbackend, passed to tofu init
  # with -backend-config. B2 rejects the conditional writes that use_lockfile
  # relies on, so state is not locked: run one apply at a time.
  backend "s3" {
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }

  # State holds the Talos and Kubernetes CA keys, so it is never written in
  # plaintext. Losing the passphrase means losing the state.
  encryption {
    key_provider "pbkdf2" "passphrase" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "default" {
      keys = key_provider.pbkdf2.passphrase
    }

    state {
      method   = method.aes_gcm.default
      enforced = true
    }

    plan {
      method   = method.aes_gcm.default
      enforced = true
    }
  }
}
