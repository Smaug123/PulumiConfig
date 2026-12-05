{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    whisper-packages = {
      url = "github:Smaug123/whisper.cpp/nix-small";
      inputs.nixpkgs.follows = "nixpkgs";
    };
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
    home-manager,
    whisper-packages,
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
        # The PureGym client (gitea.patrickstevens.co.uk/patrick/puregym-unofficial-dotnet) no
        # longer builds against this nixpkgs, and PureGym's API has moved on from it anyway. Until
        # it's rewritten, the service runs with a client which always fails: the server still
        # answers, but every gym-data endpoint returns an error.
        puregym-client = pkgs.writeShellScriptBin "PureGym.App" ''
          echo "PureGym.App: no PureGym client is installed" >&2
          exit 1
        '';
        whisper-packages = whisper-packages.packages.${system};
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
    nix.registry.nixpkgs.flake = nixpkgs;
  };
}
