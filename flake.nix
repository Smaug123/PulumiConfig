{
  description = "Web server flake";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };
  outputs = {
    nixpkgs,
    flake-utils,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (
      system: let
        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };
      in {
        devShells = let
          requirements = [pkgs.git pkgs.alejandra pkgs.lychee pkgs.jq pkgs.age (pkgs.python3.withPackages (ps: [ps.hypothesis ps.mypy ps.pytest]))];
        in {
          default = pkgs.mkShell {
            buildInputs =
              [
                pkgs.doctl
                pkgs.nixos-anywhere
                pkgs.age
                pkgs.nixos-rebuild
                # GNU sed, so that sed behaves as on Linux rather than as macOS's BSD sed does.
                pkgs.gnused
                pkgs.claude-code
                pkgs.codex
                pkgs.alejandra
              ]
              ++ requirements;
          };
          ci = pkgs.mkShell {
            buildInputs = requirements;
          };
        };
      }
    );
}
