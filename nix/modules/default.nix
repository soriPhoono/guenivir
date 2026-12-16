{ inputs, ... }: {
  imports = [
    (inputs.flake-file.lib.flakeModules.flake-parts-builder ../flake-system)
    inputs.flake-file.flakeModules.default
    inputs.flake-file.flakeModules.auto-follow

    ./inputs.nix
    ./images.nix

    # Add your nix expression here for import
  ];

  # The "flake-parts" preset imports ./modules, so the path is spelled out.
  flake-file.outputs = "inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; } ./nix/modules";
}
