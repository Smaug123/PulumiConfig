{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    robocop = {
      url = "github:Smaug123/robocop";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    robocop-dashboard = {
      url = "github:Smaug123/robocop-dashboard";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    onatrain = {
      url = "github:Smaug123/train-planner";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    nixpkgs,
    robocop,
    robocop-dashboard,
    onatrain,
    disko,
  } @ inputs: {
    # The service modules and base settings, with the packages they need. A server's own
    # configuration imports this; see nixosConfigurations.example.
    nixosModules.default = {pkgs, ...}: let
      system = pkgs.stdenv.hostPlatform.system;
    in {
      imports = [./server.nix];
      _module.args = {
        robocop = robocop.packages.${system}.default;
        robocop-dashboard = robocop-dashboard.packages.${system}.default;
        onatrain = onatrain.packages.${system}.default;
      };
    };

    # The disk layout of a droplet installed by nixos-anywhere. It's separate from the default module
    # because it must not be imported for a droplet installed any other way; see digitalocean/disk.nix.
    nixosModules.digitalocean-disk = {
      imports = [disko.nixosModules.disko ./digitalocean/disk.nix];
    };

    # A complete server with placeholder values, showing what a configuration has to supply.
    nixosConfigurations.example = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        self.nixosModules.default
        self.nixosModules.digitalocean-disk
        ./example/configuration.nix
      ];
    };

    # Runs the example server in a VM. It needs KVM: under software emulation the containers take
    # longer to start than systemd allows them.
    checks.x86_64-linux.example-vm = import ./example/vm-test.nix {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      modules = [self.nixosModules.default ./example/configuration.nix];
    };

    # The example at each stage before it goes live, which must admit only SSH and start nothing it
    # mustn't, and a new server going live.
    checks.x86_64-linux.deployment-stages-vm = import ./example/stage-vm-test.nix {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      modules = [self.nixosModules.default ./example/configuration.nix];
    };

    # What each deployment stage fences, in the example's configuration. CI evaluates it rather than
    # building it.
    checks.x86_64-linux.deployment-stages = import ./example/stages-check.nix {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      example = self.nixosConfigurations.example;
    };

    # A server whose only service is Prometheus, so that nothing else puts the containers' host
    # address on the host before its exporters start.
    checks.x86_64-linux.prometheus-alone-vm = import ./example/prometheus-alone-vm-test.nix {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      modules = [self.nixosModules.default];
    };

    # Configurations which Woodpecker's rootless Docker can't honour are refused: ones which would
    # share its host IDs, or set limits it can't enforce. CI evaluates it rather than building it.
    checks.x86_64-linux.woodpecker-docker-refusals = import ./example/woodpecker-docker-refusals.nix {
      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      example = self.nixosConfigurations.example;
    };

    # A server which backs up files but has no PostgreSQL, which the example doesn't cover. CI
    # evaluates it rather than building it.
    checks.x86_64-linux.backups-without-postgres =
      (nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          ./secrets/secrets.nix
          ./backups/backups.nix
          {
            services.backups = {
              enable = true;
              sources.files = {
                paths = ["/srv/files"];
                units = ["files.service"];
              };
            };
            services.deployment.stage = "live";
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/vda";
              fsType = "ext4";
            };
            system.stateVersion = "25.11";
          }
        ];
      })
      .config
      .system
      .build
      .toplevel;
  };
}
