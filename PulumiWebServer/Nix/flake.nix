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

    # The built site contains a copy of every original image (~1GB). We replace each copy with a
    # symlink into the images repo's source, whose store path changes only when the images do, so
    # that a change to the rest of the site (or to nixpkgs) doesn't mean shipping the images again.
    imagesSource = website.inputs.images;
    siteWithLinkedImages =
      websitePkgs.buildPackages.runCommand "patrickstevens.co.uk-linked-images" {
        nativeBuildInputs = [websitePkgs.buildPackages.diffutils];
      } ''
        cp -R ${builtWebsite}/. "$out"
        chmod -R u+w "$out"

        while IFS= read -r target || [ -n "$target" ]; do
          [ -n "$target" ] || continue
          name=$(basename "$target")
          # Hugo copies static/X to X.
          dest="$out/''${target#static/}"
          (cd ${imagesSource}/"$name" && find . -type f) | while IFS= read -r file; do
            # The images flake only publishes some file types.
            if [ ! -e "$dest/$file" ]; then
              echo "Skipping $name/$file: not in the built site" >&2
              continue
            fi
            if ! cmp -s ${imagesSource}/"$name/$file" "$dest/$file"; then
              echo "Not linking $name/$file: it differs in the built site" >&2
              exit 1
            fi
            ln -sf ${imagesSource}/"$name/$file" "$dest/$file"
          done
        done < ${imagesSource}/image-targets.txt

        broken=$(find "$out" -xtype l)
        if [ -n "$broken" ]; then
          echo "Broken symlinks: $broken" >&2
          exit 1
        fi
      '';
  in {
    packages.aarch64-linux.website = siteWithLinkedImages;

    nixosConfigurations.default = nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {
        inherit system nixpkgs self;
        website = siteWithLinkedImages;
        puregym-client = puregym-client.packages.${system}.default;
        whisper-packages = whisper-packages.packages.${system};
        robocop = robocop.packages.${system}.default;
        robocop-dashboard = robocop-dashboard.packages.${system}.default;
        onatrain = onatrain.packages.${system}.default;
      };
      modules = [
        ./configuration.nix
      ];
    };
    nix.registry.nixpkgs.flake = nixpkgs;
  };
}
