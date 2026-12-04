{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    puregym-client = {
      url = "git+https://gitea.patrickstevens.co.uk/patrick/puregym-unofficial-dotnet";
      inputs.nixpkgs.follows = "nixpkgs";
    };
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
    puregym-client,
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
        puregym-client = puregym-client.packages.${system}.default;
        whisper-packages = whisper-packages.packages.${system};
        robocop = robocop.packages.${system}.default;
        robocop-dashboard = robocop-dashboard.packages.${system}.default;
        onatrain = onatrain.packages.${system}.default;
      };
    };

    # A complete server with placeholder values, showing what a configuration has to supply.
    # The disk layout of a droplet installed by nixos-anywhere. It's separate from the default module
    # because it must not be imported for a droplet installed any other way; see digitalocean/disk.nix.
    nixosModules.digitalocean-disk = {
      imports = [disko.nixosModules.disko ./digitalocean/disk.nix];
    };

    nixosConfigurations.example = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        self.nixosModules.default
        self.nixosModules.digitalocean-disk
        ./example/configuration.nix
      ];
    };
    nix.registry.nixpkgs.flake = nixpkgs;
  };
}
