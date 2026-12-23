# The image cache: a small NixOS VM beside each cluster that keeps a copy of
# every container image its nodes pull. See "Image cache" in the README.
{ inputs, ... }:
{
  # One per cluster that has a cache, named after it.
  flake.nixosConfigurations.guenivir-dev-image-cache = inputs.nixpkgs.lib.nixosSystem {
    modules = [
      ./configuration.nix
      {
        nixpkgs.hostPlatform = "x86_64-linux";
        networking.hostName = "guenivir-dev-image-cache";
        # The same address and network as in terraform.tfvars.
        systemd.network.networks."10-lan" = {
          address = [ "192.168.122.40/24" ];
          gateway = [ "192.168.122.1" ];
          dns = [ "192.168.122.1" ];
        };
      }
    ];
  };

  perSystem =
    { pkgs, ... }:
    {
      packages.image-cache-warm = pkgs.writeShellApplication {
        name = "image-cache-warm";
        runtimeInputs = with pkgs; [
          curl
          jq
          kubectl
          talosctl
        ];
        runtimeEnv.REGISTRIES = ./registries.json;
        text = builtins.readFile ./warm.sh;
      };
    };
}
