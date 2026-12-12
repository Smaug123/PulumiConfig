# An example server, with placeholder values, to show what a configuration importing this repo's
# nixosModules.default has to supply, and so that every module can be evaluated without any real
# server's details. It enables every service.
{
  config,
  lib,
  pkgs,
  ...
}: let
  userConfig = lib.importJSON ../config.json;
  sshKeys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLE example"];
  prometheusCfg = config.services.prometheus-container;
in {
  # The hardware is a droplet installed by nixos-anywhere: see nixosModules.digitalocean-disk, which
  # flake.nix imports alongside this.

  # Networking, from a droplet description which provision/provision.py wrote for
  # provision/example-metadata.json.
  services.digitalocean-networking.enable = true;
  services.digitalocean-networking.droplet = lib.importJSON ./droplet.json;
  networking.nameservers = ["8.8.8.8"];

  services.nginx-config.website = pkgs.writeTextDir "index.html" "<p>An example site.</p>";

  services.radicale-container.enable = true;
  services.radicale-container.domain = userConfig.domain;
  services.radicale-container.subdomain = "calendar";
  services.radicale-container.enableGit = true;
  services.userconfig.user = userConfig.remoteUsername;
  services.userconfig.sshKeys = sshKeys;
  services.nginx-config.domain = userConfig.domain;
  services.nginx-config.email = userConfig.acmeEmail;
  services.nginx-config.webrootSubdomain = "www";
  services.nginx-config.staging = true;
  services.gitea-container.enable = true;
  services.gitea-container.subdomain = "gitea";
  services.gitea-container.domain = userConfig.domain;
  services.gitea-container.woodpecker-oauth-redirect = "https://woodpecker.${userConfig.domain}/authorize";
  services.miniflux-container.enable = true;
  services.miniflux-container.subdomain = "rss";
  services.miniflux-container.domain = userConfig.domain;
  services.woodpecker-config.enable = true;
  services.woodpecker-config.domain = userConfig.domain;
  # Woodpecker signs users in through Gitea, so these are Gitea usernames: nothing ties them to the
  # server's Unix user, and Nix can't check them against the Gitea admin account, whose name is a
  # secret read at runtime.
  services.woodpecker-config.admin-users = ["example-gitea-user"];
  services.grafana-container.enable = true;
  services.grafana-container.domain = userConfig.domain;
  services.grafana-container.prometheusUrl = "http://${prometheusCfg.containerAddress}:${toString prometheusCfg.port}";
  services.prometheus-container.enable = true;
  services.prometheus-container.exposeViaNginx = false;
  services.prometheus-container.domain-expiry-domains = [userConfig.domain];
  services.puregym-container.enable = true;
  services.puregym-container.domain = userConfig.domain;
  services.puregym-container.subdomain = "puregym";
  services.apps-config.enable = true;
  services.apps-config.subdomain = "apps";
  services.apps-config.domain = userConfig.domain;
  services.syncthing-container.enable = true;
  services.robocop-container.enable = true;
  services.robocop-container.subdomain = "robocop";
  services.robocop-container.domain = userConfig.domain;
  services.onatrain-container.enable = true;
  services.onatrain-container.subdomain = "onatrain";
  services.onatrain-container.domain = userConfig.domain;

  services.json-secrets.enable = true;
  services.backups.enable = true;
  services.deployment.stage = "live";

  services.public-dns.enable = true;
  services.public-dns.zone = userConfig.domain;
  services.public-dns.ipv4 = config.services.digitalocean-networking.droplet.public.ipv4.address;
  services.public-dns.ipv6 = lib.mapNullable (a: a.address) config.services.digitalocean-networking.droplet.public.ipv6;
  # Syncthing's clients connect to its ports directly, so it has a name but no virtual host.
  services.public-dns.extraNames = ["syncthing.${userConfig.domain}"];
  services.public-dns.cnames."www.${userConfig.domain}" = userConfig.domain;

  system.stateVersion = "23.05";
  networking.hostName = userConfig.name;
  users.users.root.openssh.authorizedKeys.keys = sshKeys;
  users.extraGroups.docker.members = [userConfig.remoteUsername];
}
