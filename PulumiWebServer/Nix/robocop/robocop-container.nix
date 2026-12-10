{
  config,
  pkgs,
  lib,
  robocop,
  robocop-dashboard,
  primaryInterface,
  ...
}: let
  cfg = config.services.robocop-container;
  # Container networking
  hostAddress = config.services.container-host-address.address;
  containerAddress = "192.168.100.4";
in {
  options.services.robocop-container = {
    enable = lib.mkEnableOption "Robocop server (containerised)";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      example = "robocop";
      description = lib.mdDoc "Subdomain in which to put the Robocop server";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Robocop port inside container";
      default = 8259;
    };
  };

  config = lib.mkIf cfg.enable {
    # Create robocop user/group on the host with explicit UIDs matching the container.
    # These are historical details: the UID/GID that were auto-allocated before we moved to containers.
    users.users.robocop = {
      uid = 988;
      isSystemUser = true;
      group = "robocop";
    };
    users.groups.robocop.gid = 983;

    # NAT for container outbound access (required for GitHub and OpenAI API calls)
    networking.nat = {
      enable = true;
      internalInterfaces = ["ve-robocop"];
      externalInterface = primaryInterface;
    };

    # Secrets are managed by json-secrets and bind-mounted into the container.

    containers.robocop = {
      autoStart = true;
      privateNetwork = true;
      hostAddress = hostAddress;
      localAddress = containerAddress;

      bindMounts = {
        "/run/secrets/robocop_github_app_id" = {
          hostPath = "/run/secrets/robocop_github_app_id";
          isReadOnly = true;
        };
        "/run/secrets/robocop_github_private_key" = {
          hostPath = "/run/secrets/robocop_github_private_key";
          isReadOnly = true;
        };
        "/run/secrets/robocop_github_webhook_secret" = {
          hostPath = "/run/secrets/robocop_github_webhook_secret";
          isReadOnly = true;
        };
        "/run/secrets/robocop_openai_api_key" = {
          hostPath = "/run/secrets/robocop_openai_api_key";
          isReadOnly = true;
        };
        "/run/secrets/robocop_openai_webhook_secret" = {
          hostPath = "/run/secrets/robocop_openai_webhook_secret";
          isReadOnly = true;
        };
        "/run/secrets/robocop_target_github_user_id" = {
          hostPath = "/run/secrets/robocop_target_github_user_id";
          isReadOnly = true;
        };
        "/run/secrets/robocop_status_auth_token" = {
          hostPath = "/run/secrets/robocop_status_auth_token";
          isReadOnly = true;
        };
        # Bind-mount the robocop package from the host's nix store
        robocop-package = {
          hostPath = "${robocop}";
          mountPoint = "${robocop}";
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

        # The robocop user needs to exist in the container with matching UID/GID
        users.users.robocop = {
          uid = 988;
          isSystemUser = true;
          group = "robocop";
        };
        users.groups.robocop.gid = 983;

        systemd.services.robocop-server = {
          description = "robocop-server";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            Restart = "always";
            Type = "simple";
            User = "robocop";
            Group = "robocop";
            ExecStart = "${robocop}/bin/robocop-server";
            WorkingDirectory = "/var/lib/robocop";
            StateDirectory = "robocop";
            StateDirectoryMode = "0700";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
          };
          environment = {
            PORT = toString cfg.port;
            STATE_DIR = "/var/lib/robocop";
            GITHUB_APP_ID_FILE = "/run/secrets/robocop_github_app_id";
            GITHUB_PRIVATE_KEY_FILE = "/run/secrets/robocop_github_private_key";
            GITHUB_WEBHOOK_SECRET_FILE = "/run/secrets/robocop_github_webhook_secret";
            OPENAI_API_KEY_FILE = "/run/secrets/robocop_openai_api_key";
            OPENAI_WEBHOOK_SECRET_FILE = "/run/secrets/robocop_openai_webhook_secret";
            TARGET_GITHUB_USER_ID_FILE = "/run/secrets/robocop_target_github_user_id";
            STATUS_AUTH_TOKEN_FILE = "/run/secrets/robocop_status_auth_token";
          };
        };

        # Allow inbound traffic on robocop port.
        # Note: robocop-server binds to 0.0.0.0 (see robocop-server/src/main.rs),
        # so it's reachable from the host via containerAddress.
        networking.firewall.allowedTCPPorts = [cfg.port];
      };
    };

    # nginx on the host proxies to the container
    # Dashboard is served directly from host since it's static files
    services.nginx.virtualHosts."${cfg.subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/ui/" = {
        alias = "${robocop-dashboard}/";
      };
      locations."= /ui" = {
        return = "301 /ui/";
      };
      locations."/openai-dashboard/" = {
        alias = "${robocop-dashboard}/";
      };
      locations."= /openai-dashboard" = {
        return = "301 /openai-dashboard/";
      };
      locations."/" = {
        proxyPass = "http://${containerAddress}:${toString cfg.port}/";
        extraConfig = ''
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;
        '';
      };
    };
  };
}
