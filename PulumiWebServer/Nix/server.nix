# Everything this repo provides for a server: the service modules, each off until enabled, and some
# base settings. A configuration which imports this supplies the server's own values (domain,
# hardware, networking, SSH keys, which services to enable); see example/configuration.nix.
{pkgs, ...}: {
  imports = [
    ./apps/apps.nix
    ./backups/backups.nix
    ./container-host-address.nix
    ./container-isolation.nix
    ./container-journal.nix
    ./deployment/deployment.nix
    ./digitalocean/networking.nix
    ./radicale/radicale-container.nix
    ./syncthing/syncthing-container.nix
    ./gitea/gitea-container.nix
    ./miniflux/miniflux-container.nix
    ./userconfig.nix
    ./nginx/nginx.nix
    ./woodpecker/woodpecker.nix
    ./prometheus/prometheus-container.nix
    ./grafana/grafana-container.nix
    ./puregym/puregym-container.nix
    ./robocop/robocop-container.nix
    ./onatrain/onatrain-container.nix
    ./public-dns/public-dns.nix
    ./secrets/secrets.nix
  ];

  services.journald.settings.Journal.SystemMaxUse = "100M";

  nix = {
    settings = {
      auto-optimise-store = true;
      builders-use-substitutes = true;
      experimental-features = ["nix-command" "flakes"];
      extra-substituters = [
        "https://smaug123.cachix.org"
      ];
      extra-trusted-public-keys = [
        "smaug123.cachix.org-1:Nbq3ZdVdovTUXweXB7FCUXl2lCMlBPYcaQ0cAA1OjJ0="
      ];
    };
    package = pkgs.nixVersions.latest;
    extraOptions = ''
      experimental-features = ca-derivations flakes
    '';
  };

  boot.tmp.cleanOnBoot = true;
  zramSwap.enable = true;
  services.openssh.enable = true;

  virtualisation.docker = {
    enable = true;
  };

  security.pam.loginLimits = [
    {
      domain = "*";
      type = "soft";
      item = "nofile";
      value = "8192";
    }
  ];
}
