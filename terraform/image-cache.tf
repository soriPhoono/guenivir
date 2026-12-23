# A NixOS VM that keeps a copy of every container image the nodes pull, so a
# slow connection doesn't hold up a rebuild. Its system is in
# nix/modules/image-cache/. See "Image cache" in the README.
locals {
  # The registries it caches and their ports, which the VM reads too.
  image_cache_registries = jsondecode(file("${path.root}/../nix/modules/image-cache/registries.json"))
}

resource "proxmox_virtual_environment_file" "image_cache" {
  count = var.image_cache == null ? 0 : 1

  node_name    = var.image_cache.host
  datastore_id = var.image_datastore
  content_type = "import"

  source_file {
    path      = "${path.root}/../${var.image_cache.image}"
    file_name = "${var.cluster_name}-image-cache.qcow2"
  }

  # Only seeds the VM's first disk, so a new build isn't uploaded again.
  lifecycle {
    ignore_changes = [source_file]
  }
}

resource "proxmox_virtual_environment_vm" "image_cache" {
  count = var.image_cache == null ? 0 : 1

  name      = "${var.cluster_name}-image-cache"
  node_name = var.image_cache.host
  tags      = ["image-cache", "nixos", var.cluster_name]

  machine       = "q35"
  scsi_hardware = "virtio-scsi-single"
  on_boot       = true

  agent {
    enabled = true
  }

  cpu {
    cores = 2
    type  = "x86-64-v2-AES"
  }

  memory {
    dedicated = var.image_cache.memory_mb
  }

  # The system.
  disk {
    datastore_id = var.vm_datastore
    import_from  = proxmox_virtual_environment_file.image_cache[0].id
    interface    = "scsi0"
    size         = 16
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  # The images. The VM finds and formats it by its scsi1 device ID.
  disk {
    datastore_id = var.vm_datastore
    interface    = "scsi1"
    size         = var.image_cache.disk_gb
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge = var.network_bridge
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    ignore_changes = [disk[0].import_from]
  }
}
