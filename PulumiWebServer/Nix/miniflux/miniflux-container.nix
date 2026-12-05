{
  config,
  pkgs,
  lib,
  primaryInterface,
  ...
}: let
  cfg = config.services.miniflux-container;
  # Container networking
  hostAddress = "192.168.100.1";
  containerAddress = "192.168.100.9";
in {
  options.services.miniflux-container = {
    enable = lib.mkEnableOption "Miniflux RSS reader (containerised)";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      example = "rss";
      description = lib.mdDoc "Subdomain in which to put Miniflux";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Miniflux port inside container";
      default = 8080;
    };
  };

  config = lib.mkIf cfg.enable {
    # Create miniflux user/group on the host with explicit UIDs matching the container.
    users.users.miniflux = {
      uid = 993;
      isSystemUser = true;
      group = "miniflux";
    };
    users.groups.miniflux.gid = 991;

    # NAT for container outbound access (required for fetching RSS feeds)
    networking.nat = {
      enable = true;
      internalInterfaces = ["ve-miniflux"];
      externalInterface = primaryInterface;
    };

    # Allow container to connect to PostgreSQL on the host
    networking.firewall.interfaces."ve-miniflux".allowedTCPPorts = [5432];

    # Secrets are managed by json-secrets and bind-mounted into the container.

    # PostgreSQL on host needs to listen on bridge and allow miniflux connections
    services.postgresql = {
      enable = true;
      package = pkgs.postgresql_18;
      enableTCPIP = true;
      # Listen on bridge interface for container access
      settings = {
        listen_addresses = lib.mkForce "localhost,${hostAddress}";
      };
      authentication = lib.mkAfter ''
        # Allow miniflux container to connect via TCP with password
        host miniflux miniflux ${containerAddress}/32 md5
      '';
      ensureDatabases = ["miniflux"];
      ensureUsers = [
        {
          name = "miniflux";
          ensureDBOwnership = true;
        }
      ];
    };

    # Create network interface before PostgreSQL starts
    systemd.services.container-network-miniflux = {
      description = "Setup miniflux container network";
      wantedBy = ["multi-user.target"];
      before = ["postgresql.service" "container@miniflux.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        # Add host address to loopback (idempotent)
        ${pkgs.iproute2}/bin/ip addr add ${hostAddress}/32 dev lo 2>/dev/null || true
      '';
    };

    systemd.services.postgresql.after = ["container-network-miniflux.service"];
    systemd.services.postgresql.wants = ["container-network-miniflux.service"];

    # Set miniflux's password once PostgreSQL has created its role. The role comes from ensureUsers,
    # which postgresql-setup.service applies after postgresql.service starts, and postgresql.target
    # is reached only after both.
    systemd.services.miniflux-db-password = {
      description = "Set miniflux PostgreSQL password";
      after = ["postgresql.target"];
      requires = ["postgresql.target"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "postgres";
        # Only root and the miniflux group can read the secret, so systemd reads it for us.
        LoadCredential = "db_password:/run/secrets/miniflux_db_password";
      };
      # Without ON_ERROR_STOP, psql exits 0 even when the ALTER USER fails.
      script = ''
                ${pkgs.postgresql}/bin/psql -v ON_ERROR_STOP=1 <<'EOF'
        \set password `cat "$CREDENTIALS_DIRECTORY/db_password"`
        ALTER USER miniflux WITH PASSWORD :'password';
        EOF
      '';
    };

    # Ensure the container waits for the database password to be set
    systemd.services."container@miniflux" = {
      after = ["miniflux-db-password.service"];
      wants = ["miniflux-db-password.service"];
    };

    services.backups.sources.miniflux = {
      postgresDatabases = ["miniflux"];
      units = ["container@miniflux.service"];
    };

    containers.miniflux = {
      autoStart = true;
      privateNetwork = true;
      hostAddress = hostAddress;
      localAddress = containerAddress;

      bindMounts = {
        "/run/secrets/miniflux_admin_password" = {
          hostPath = "/run/secrets/miniflux_admin_password";
          isReadOnly = true;
        };
        "/run/secrets/miniflux_db_password" = {
          hostPath = "/run/secrets/miniflux_db_password";
          isReadOnly = true;
        };
      };

      config = {
        config,
        pkgs,
        lib,
        ...
      }: {
        system.stateVersion = "23.05";

        # Network configuration: use the host as the default gateway for outbound traffic
        networking.defaultGateway = hostAddress;

        # The miniflux user needs to exist in the container with matching UID/GID
        users.users.miniflux = {
          uid = 993;
          isSystemUser = true;
          group = "miniflux";
        };
        users.groups.miniflux.gid = 991;

        services.miniflux = {
          enable = true;
          createDatabaseLocally = false;
          adminCredentialsFile = "/run/secrets/miniflux_admin_password";
          config = {
            LISTEN_ADDR = "0.0.0.0:${toString cfg.port}";
          };
        };

        # Override miniflux service to inject DATABASE_URL with password from secret.
        # We wrap ExecStart rather than using EnvironmentFile because systemd loads
        # EnvironmentFile before running ExecStartPre, causing a chicken-and-egg problem.
        systemd.services.miniflux.serviceConfig.ExecStart = let
          wrapper = pkgs.writeShellScript "miniflux-wrapper" ''
            export DATABASE_URL="postgres://miniflux:$(cat /run/secrets/miniflux_db_password)@${hostAddress}/miniflux?sslmode=disable"
            exec ${pkgs.miniflux}/bin/miniflux
          '';
        in
          lib.mkForce wrapper;
        # Disable DynamicUser so we use the static miniflux user (uid 993) that owns the secrets
        systemd.services.miniflux.serviceConfig.DynamicUser = lib.mkForce false;

        # Allow inbound traffic on miniflux port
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
  };
}
