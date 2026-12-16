# Container images the cluster runs that no upstream publishes in a form
# guenivir can use. They are legacyPackages, not packages, so `nix flake check`
# and its CI job don't build them on every push; the images workflow does.
{ inputs, ... }:
{
  # Hermes keeps its own lock, nixpkgs above all: its front-end builds
  # segfault under the newer Node in guenivir's.
  flake-file.inputs.hermes-agent = {
    url = "github:soriPhoono/hermes-agent/feat/nix-profile-bot-mode";
    inputs = {
      nixpkgs.autoFollow = false;
      home-manager.autoFollow = false;
      pyproject-build-systems.autoFollow = false;
      pyproject-nix.autoFollow = false;
      uv2nix.autoFollow = false;
    };
  };

  perSystem =
    { pkgs, inputs', ... }:
    let
      # Only the Matrix extras (mautrix with E2EE, libolm): agents in the
      # cluster talk on the shared homeserver and nowhere else.
      hermes = inputs'.hermes-agent.packages.minimal.override {
        defaultDependencyGroups = [ "matrix" ];
      };
    in
    {
      # Upstream's image starts as root under s6-overlay to remap its user,
      # which Pod Security "restricted" forbids. This one runs Hermes's gateway
      # as UID 10000 from the start, under tini, which reaps the processes its
      # tools leave behind. HERMES_HOME is the agent's volume.
      legacyPackages.images.hermes = pkgs.dockerTools.streamLayeredImage {
        name = "ghcr.io/soriphoono/guenivir-hermes";
        # The Hermes version, the fork commit it was built from, and this
        # image's own revision: bump `r` whenever the image changes without a
        # flake.lock update, so every change gets a new tag.
        tag = "${hermes.version}-${inputs.hermes-agent.shortRev or "dirty"}-r2";
        contents = [
          hermes
          pkgs.tini
          pkgs.cacert
          pkgs.tzdata
          # Hermes's file tools (read, search, write, patch) run these through
          # bash in its local terminal backend, even where the terminal tool
          # itself is disabled.
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
          pkgs.diffutils
          pkgs.gnupatch
          pkgs.file
          pkgs.ripgrep
        ];
        fakeRootCommands = ''
          mkdir -p tmp data
          chmod 1777 tmp
          chown 10000:10000 data
        '';
        config = {
          User = "10000:10000";
          WorkingDir = "/data";
          Entrypoint = [
            "/bin/tini"
            "--"
            "/bin/hermes"
          ];
          Cmd = [
            "gateway"
            "run"
          ];
          Env = [
            "PATH=/bin"
            "SHELL=/bin/bash"
            "HERMES_HOME=/data"
            "HOME=/data/home"
            "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
            "TZDIR=/share/zoneinfo"
          ];
          Labels."org.opencontainers.image.source" = "https://github.com/soriPhoono/guenivir";
        };
      };
    };
}
