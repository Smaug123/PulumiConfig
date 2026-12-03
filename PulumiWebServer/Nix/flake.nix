{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    website = {
      url = "github:Smaug123/static-site-pipeline";
      inputs.nixpkgs.follows = "nixpkgs";
    };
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
  };

  outputs = {
    self,
    nixpkgs,
    home-manager,
    website,
    puregym-client,
    whisper-packages,
    robocop,
    robocop-dashboard,
    onatrain,
  } @ inputs: let
    system = "x86_64-linux";

    # The website is platform-independent data, so we build it natively on an aarch64-linux builder
    # rather than for x86_64-linux under Rosetta, where .NET (used by its Anki decks) crashes.
    websitePkgs = import nixpkgs {
      localSystem = "aarch64-linux";
      crossSystem = system;
    };
    builtWebsite = website.lib.mkWebsite {pkgs = websitePkgs;};
  in {
    packages.aarch64-linux.website = builtWebsite;

    nixosConfigurations.default = nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit system nixpkgs self;
        puregym-client = puregym-client.packages.${system}.default;
        whisper-packages = whisper-packages.packages.${system};
        robocop = robocop.packages.${system}.default;
        robocop-dashboard = robocop-dashboard.packages.${system}.default;
        onatrain = onatrain.packages.${system}.default;
      };
      modules = [
        ./configuration.nix
        {services.nginx-config.website = builtWebsite;}
      ];
    };
    nix.registry.nixpkgs.flake = nixpkgs;
  };
}
