{
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.services.prometheus-container;
  # Container networking
  hostAddress = config.services.container-host-address.address;
  # Data directory for Prometheus
  dataDir = "/preserve/prometheus";
  # Written by the domain-expiry service, read by node exporter
  domainExpiryDir = "/var/lib/domain-expiry";
in {
  options.services.prometheus-container = {
    enable = lib.mkEnableOption "Prometheus monitoring (containerised)";
    exposeViaNginx = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = lib.mdDoc "Whether to expose the Prometheus UI through the host nginx instance.";
    };
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure when exposing the Prometheus UI";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "prometheus";
      description = lib.mdDoc "Subdomain for the Prometheus web UI when exposed via nginx";
    };
    containerAddress = lib.mkOption {
      type = lib.types.str;
      description = lib.mdDoc "IP address of the Prometheus container";
      default = "192.168.100.6";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Prometheus port inside container";
      default = 9002;
    };
    node-exporter-port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Host port for node exporter";
      default = 9003;
    };
    domain-expiry-domains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = lib.mdDoc "Domains whose registration expiry to look up daily over RDAP.";
      example = ["example.com"];
    };
    extraScrapeConfigs = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      description = lib.mdDoc "Additional Prometheus scrape configurations.";
      default = [];
      example = [
        {
          job_name = "my-service";
          static_configs = [{targets = ["192.168.100.5:8080"];}];
        }
      ];
    };
  };

  config = lib.mkIf cfg.enable {
    # Create prometheus user/group on the host with explicit UIDs matching the container.
    users.users.prometheus = {
      uid = 255;
      isSystemUser = true;
      group = "prometheus";
    };
    users.groups.prometheus.gid = 255;

    # Ensure the data directory exists and is owned by prometheus
    systemd.tmpfiles.rules = [
      "d ${dataDir} 0750 prometheus prometheus -"
      "Z ${dataDir} - prometheus prometheus -"
    ];

    # === EXPORTERS RUN ON HOST ===
    # They need access to host resources (systemd, nginx, etc.)

    # Allow containers to reach exporters on the host via veth interfaces
    networking.firewall.interfaces."ve-+" = {
      allowedTCPPorts = [cfg.node-exporter-port 9113];
    };

    # Domain expiry dates, looked up once a day and served by node exporter's textfile collector.
    # (Exporters that look up on scrape get rate-limited by registries, Nominet for hours.)
    users.users.domain-expiry = {
      isSystemUser = true;
      group = "domain-expiry";
    };
    users.groups.domain-expiry = {};

    systemd.services.domain-expiry = {
      description = "Look up domain expiry dates over RDAP";
      wants = ["network-online.target"];
      after = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        User = "domain-expiry";
        Group = "domain-expiry";
        # Not DynamicUser: that would put this under /var/lib/private, which node exporter can't read.
        StateDirectory = "domain-expiry";
        StateDirectoryMode = "0755";
        ExecStart = lib.escapeShellArgs ([
            "${pkgs.writeShellApplication {
              name = "domain-expiry";
              runtimeInputs = [pkgs.curl pkgs.jq pkgs.coreutils];
              text = builtins.readFile ./domain-expiry.sh;
            }}/bin/domain-expiry"
            domainExpiryDir
          ]
          ++ cfg.domain-expiry-domains);
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.timers.domain-expiry = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        # Also look up shortly after boot or deploy, so a fresh machine doesn't wait a day. There's
        # no random delay, because systemd would apply it to this too, and one machine's daily
        # lookups don't need spreading out.
        OnActiveSec = "1min";
      };
    };

    # The exporters listen on the host address from boot, before the container's link is up.
    services.container-host-address.neededBy = ["prometheus-node-exporter.service" "prometheus-nginx-exporter.service"];

    # Node exporter on host
    services.prometheus.exporters.node = {
      enable = true;
      enabledCollectors = ["systemd"];
      extraFlags = ["--collector.textfile.directory=${domainExpiryDir}"];
      port = cfg.node-exporter-port;
      # Listen on bridge interface so container can reach it
      listenAddress = hostAddress;
    };

    # Nginx exporter on host
    services.prometheus.exporters.nginx = {
      enable = true;
      # Listen on bridge interface so container can reach it
      listenAddress = hostAddress;
    };

    # === PROMETHEUS SERVER IN CONTAINER ===

    containers.prometheus = {
      autoStart = true;
      privateNetwork = true;
      hostAddress = hostAddress;
      localAddress = cfg.containerAddress;

      bindMounts = {
        # Prometheus stateDir is relative to /var/lib/, so we mount to the actual path it uses
        "/var/lib/prometheus2" = {
          hostPath = dataDir;
          isReadOnly = false;
        };
      };

      config = {
        config,
        pkgs,
        ...
      }: {
        system.stateVersion = "23.05";

        # The prometheus user needs to exist in the container with matching UID/GID
        users.users.prometheus = {
          uid = 255;
          isSystemUser = true;
          group = "prometheus";
        };
        users.groups.prometheus.gid = 255;

        services.prometheus = {
          enable = true;
          port = cfg.port;
          listenAddress = "0.0.0.0";
          stateDir = "prometheus2";
          retentionTime = "60d";

          # Scrape exporters on the host via bridge IP
          scrapeConfigs =
            [
              {
                job_name = "node";
                static_configs = [
                  {
                    targets = ["${hostAddress}:${toString cfg.node-exporter-port}"];
                  }
                ];
              }
              {
                job_name = "nginx";
                static_configs = [
                  {
                    # nginx exporter default port
                    targets = ["${hostAddress}:9113"];
                  }
                ];
              }
            ]
            ++ cfg.extraScrapeConfigs;
        };

        # Allow inbound traffic on prometheus port
        networking.firewall.allowedTCPPorts = [cfg.port];
      };
    };

    # Keep Prometheus private by default. Grafana and scrapers use the internal
    # container address directly, so nginx is only needed for intentional public exposure.
    services.nginx.virtualHosts = lib.mkIf cfg.exposeViaNginx {
      "${cfg.subdomain}.${cfg.domain}" = {
        forceSSL = true;
        enableACME = true;
        locations."/" = {
          proxyPass = "http://${cfg.containerAddress}:${toString cfg.port}/";
        };
      };
    };
  };
}
