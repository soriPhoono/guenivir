# A pull-through cache for each registry in registries.json, on its own port.
# Distribution caches one registry per process, so there is one service each.
{
  lib,
  modulesPath,
  pkgs,
  ...
}:
let
  registries = lib.importJSON ./registries.json;
  dataDir = "/var/lib/image-cache";

  configFile =
    name:
    { port, upstream }:
    (pkgs.formats.yaml { }).generate "image-cache-${name}.yaml" {
      version = "0.1";
      log.level = "warn";
      storage.filesystem.rootdirectory = "${dataDir}/${name}";
      http.addr = ":${toString port}";
      proxy = {
        remoteurl = upstream;
        # Keep images for good. By default they go after a week, even if used.
        ttl = "0s";
        cachewritetimeout = "1h";
      };
    };
in
{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    "${modulesPath}/profiles/qemu-guest.nix"
    "${modulesPath}/virtualisation/disk-image.nix"
  ];

  # The disk image OpenTofu uploads to Proxmox. It only seeds the VM's first
  # disk; later changes go in with nixos-rebuild.
  image = {
    baseName = "guenivir-image-cache";
    efiSupport = false;
  };
  boot.loader.grub.devices = [ "/dev/sda" ];
  services.qemuGuest.enable = true;

  # Images are on a disk of their own, so replacing the system keeps them.
  fileSystems.${dataDir} = {
    device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1";
    fsType = "ext4";
    autoFormat = true;
  };

  users.users.image-cache = {
    isSystemUser = true;
    group = "image-cache";
  };
  users.groups.image-cache = { };

  systemd = {
    services = lib.mapAttrs' (
      name: registry:
      lib.nameValuePair "image-cache-${name}" {
        description = "Image cache for ${name}";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        unitConfig.RequiresMountsFor = dataDir;
        # One connection per download, so giving up on a stalled one and trying
        # again gets a new connection. HTTP/2 would reuse the stalled one.
        environment = {
          GODEBUG = "http2client=0";
          OTEL_TRACES_EXPORTER = "none";
        };
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.distribution} serve ${configFile name registry}";
          User = "image-cache";
          Group = "image-cache";
          Restart = "always";
          RestartSec = 5;
          ReadWritePaths = [ dataDir ];
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
        };
      }
    ) registries;
    tmpfiles.rules = [
      "d ${dataDir} 0750 image-cache image-cache -"
    ]
    ++ map (name: "d ${dataDir}/${name} 0750 image-cache image-cache -") (lib.attrNames registries);
    network = {
      enable = true;
      networks."10-lan".matchConfig.Type = "ether";
    };
  };

  networking = {
    useDHCP = false;
    firewall.allowedTCPPorts = map (r: r.port) (lib.attrValues registries);
  };

  # The admin's key, for nixos-rebuild.
  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
  };
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMsLDpds7sJGuczBvZEIkqEBwjdk22MbiML/WYzHwzkT"
  ];

  # The VM has 1 GiB, and nixos-rebuild builds elsewhere.
  zramSwap.enable = true;
  nix.gc = {
    automatic = true;
    options = "--delete-older-than 14d";
  };
  boot.loader.grub.configurationLimit = 5;

  system.stateVersion = "27.05";
}
