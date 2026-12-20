{
  config,
  pkgs,
  lib,
  primaryInterface,
  ...
}: let
  cfg = config.services.puregym-container;
  # Container networking
  hostAddress = config.services.container-host-address.address;
  containerAddress = "192.168.100.5";
in {
  options.services.puregym-container = {
    enable = lib.mkEnableOption "PureGym attendance tracking (containerised)";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      example = "puregym";
      description = lib.mdDoc "Subdomain in which to put the PureGym server";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "PureGym port inside container";
      default = 1735;
    };
    authUrl = lib.mkOption {
      type = lib.types.str;
      description = lib.mdDoc "Where to sign in to PureGym's API";
      default = "https://auth.puregym.com/connect/token";
    };
    apiUrl = lib.mkOption {
      type = lib.types.str;
      description = lib.mdDoc "PureGym's API, without a trailing slash";
      default = "https://capi.puregym.com/api";
    };
  };

  config = lib.mkIf cfg.enable {
    # Create puregym user/group on the host with explicit UIDs matching the container.
    # These are historical details: the UID/GID that were auto-allocated before we moved to containers.
    users.users.puregym = {
      uid = 990;
      isSystemUser = true;
      group = "puregym";
    };
    users.groups.puregym.gid = 986;

    # NAT for container outbound access (required for PureGym API calls)
    networking.nat = {
      enable = true;
      internalInterfaces = ["ve-puregym"];
      externalInterface = primaryInterface;
    };

    # Secrets are managed by json-secrets and bind-mounted into the container.

    # It signs in to your PureGym account.
    services.deployment.externalUnits = ["container@puregym.service"];

    containers.puregym = {
      autoStart = true;
      privateNetwork = true;
      hostAddress = hostAddress;
      localAddress = containerAddress;

      bindMounts = {
        "/run/secrets/puregym_email" = {
          hostPath = "/run/secrets/puregym_email";
          isReadOnly = true;
        };
        "/run/secrets/puregym_pin" = {
          hostPath = "/run/secrets/puregym_pin";
          isReadOnly = true;
        };
      };

      config = {
        config,
        pkgs,
        ...
      }: {
        system.stateVersion = "23.05";

        # Network configuration: use the host as the default gateway for outbound traffic
        networking.defaultGateway = hostAddress;

        # The puregym user needs to exist in the container with matching UID/GID
        users.users.puregym = {
          uid = 990;
          isSystemUser = true;
          group = "puregym";
        };
        users.groups.puregym.gid = 986;

        # Signs in to PureGym's API when it's first asked for a gym's attendance, and keeps the
        # token in memory until it expires.
        systemd.services.puregym-server = {
          description = "puregym-server";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            Restart = "always";
            Type = "exec";
            User = "puregym";
            Group = "puregym";
            ExecStart = "${pkgs.python3}/bin/python ${./puregym.py}";
          };
          environment = {
            PUREGYM_PORT = toString cfg.port;
            PUREGYM_AUTH_URL = cfg.authUrl;
            PUREGYM_API_URL = cfg.apiUrl;
            PUREGYM_EMAIL_FILE = "/run/secrets/puregym_email";
            PUREGYM_PIN_FILE = "/run/secrets/puregym_pin";
          };
        };

        # Allow inbound traffic on puregym port
        networking.firewall.allowedTCPPorts = [cfg.port];
      };
    };

    # nginx on the host proxies to the container
    services.nginx.virtualHosts."${cfg.subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        proxyPass = "http://${containerAddress}:${toString cfg.port}/";
      };
    };

    # Grafana dashboard - stays on host since Grafana reads from /etc
    environment.etc."grafana-dashboards/puregym.json" = {
      source = ../grafana/puregym.json;
      group = "grafana";
      user = "grafana";
      mode = "0440";
    };

    # Prometheus scrape config for PureGym metrics
    services.prometheus-container.extraScrapeConfigs = [
      {
        job_name = "gym-fullness";
        static_configs = [
          {
            targets = ["${containerAddress}:${toString cfg.port}"];
          }
        ];
        params = {gym_id = ["19"];};
        metrics_path = "/fullness-prometheus";
        scrape_interval = "5m";
      }
    ];
  };
}
