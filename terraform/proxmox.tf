locals {
  # Dev runs one control plane and one worker, which with the image cache's
  # 1 GiB fill the 22 GiB its nested Proxmox can spare. Production is larger to
  # leave room for Rook Ceph.
  node_sizes = {
    dev = {
      controlplane = { cores = 2, memory_mb = 7168 }
      worker       = { cores = 8, memory_mb = 14336 }
    }
    prod = {
      controlplane = { cores = 4, memory_mb = 8192 }
      worker       = { cores = 8, memory_mb = 16384 }
    }
  }[var.environment]

  nodes = merge(
    { "${var.cluster_name}-cp" = merge(var.control_plane, { role = "controlplane" }) },
    { for name, node in var.workers : "${var.cluster_name}-${name}" => merge(node, { role = "worker" }) },
  )
}

resource "talos_image_factory_schematic" "this" {
  schematic = yamlencode({
    customization = {
      systemExtensions = {
        officialExtensions = ["siderolabs/qemu-guest-agent"]
      }
    }
  })
}

data "talos_image_factory_urls" "this" {
  talos_version     = var.talos_version
  schematic_id      = talos_image_factory_schematic.this.id
  platform          = "nocloud"
  disk_image_format = "qcow2"
}

resource "proxmox_download_file" "talos" {
  for_each = toset([for node in local.nodes : node.host])

  node_name    = each.key
  datastore_id = var.image_datastore
  content_type = "import"
  file_name    = "${var.cluster_name}-talos-${var.talos_version}.qcow2"
  url          = data.talos_image_factory_urls.this.urls.disk_image
  overwrite    = false
}

resource "proxmox_virtual_environment_vm" "node" {
  for_each = local.nodes

  # New nodes pull images right away, so the cache comes first.
  depends_on = [proxmox_virtual_environment_vm.image_cache]

  name      = each.key
  node_name = each.value.host
  tags      = ["talos", var.cluster_name, each.value.role]

  machine       = "q35"
  scsi_hardware = "virtio-scsi-single"

  agent {
    enabled = true
  }

  cpu {
    cores = coalesce(each.value.cores, local.node_sizes[each.value.role].cores)
    # Workers pass the host CPU through, virtualization extensions included,
    # so KubeVirt can use /dev/kvm. The control plane runs no VMs.
    type = each.value.role == "worker" ? "host" : "x86-64-v2-AES"
  }

  memory {
    dedicated = coalesce(each.value.memory_mb, local.node_sizes[each.value.role].memory_mb)
  }

  disk {
    datastore_id = var.vm_datastore
    import_from  = proxmox_download_file.talos[each.value.host].id
    interface    = "scsi0"
    size         = each.value.disk_gb
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  # Left raw for Rook, which finds it by its scsi1 device ID.
  dynamic "disk" {
    for_each = try(each.value.ceph_disk_gb, null) == null ? [] : [each.value.ceph_disk_gb]

    content {
      datastore_id = var.vm_datastore
      interface    = "scsi1"
      size         = disk.value
      iothread     = true
      discard      = "on"
      ssd          = true
    }
  }

  network_device {
    bridge = var.network_bridge
  }

  operating_system {
    type = "l26"
  }

  # Talos's nocloud image reads its static address from this cloud-init drive.
  initialization {
    datastore_id = var.vm_datastore

    dns {
      servers = var.network.dns_servers
    }

    ip_config {
      ipv4 {
        address = "${each.value.ip}/${var.network.prefix_length}"
        gateway = var.network.gateway
      }
    }
  }

  lifecycle {
    # The image only seeds a new disk. Talos upgrades itself in place, so a new
    # image must not replace running nodes.
    ignore_changes = [disk[0].import_from]
  }
}
