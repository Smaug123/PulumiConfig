{
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.services.woodpecker-config;
in {
  options.services.woodpecker-config = {
    enable = lib.mkEnableOption "Woodpecker CI server";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "woodpecker";
      description = lib.mdDoc "Subdomain in which to put Woodpecker";
    };
    agent-subdomain = lib.mkOption {
      type = lib.types.str;
      default = "woodpecker-agent";
      description = lib.mdDoc "Subdomain to open for Woodpecker agent gRPC";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Woodpecker localhost port";
      default = 9001;
    };
    grpc-port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Woodpecker server-agent communication port";
      default = 9010;
    };
    admin-users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = lib.mdDoc "List of admin usernames within the Woodpecker instance";
      default = [];
    };
  };

  config = lib.mkIf cfg.enable {
    # Secrets are managed by json-secrets

    services.woodpecker-server = {
      enable = true;
      # The server keeps its data in SQLite, its default database, but Woodpecker only includes
      # SQLite when built with the `sqlite` tag, which nixpkgs doesn't set. Without it, the server
      # exits at startup with "database driver 'sqlite3' not supported".
      package = pkgs.woodpecker-server.overrideAttrs (old: {
        tags = (old.tags or []) ++ ["sqlite"];
      });
      environment = {
        WOODPECKER_HOST = "https://${cfg.subdomain}.${cfg.domain}";
        # nginx proxies to this address. Given localhost, nginx tries [::1] too, where nothing listens.
        WOODPECKER_SERVER_ADDR = "127.0.0.1:${toString cfg.port}";
        WOODPECKER_LOG_LEVEL = "debug";
        WOODPECKER_GITEA = "true";
        WOODPECKER_GITEA_URL = "https://${config.services.gitea-container.subdomain}.${config.services.gitea-container.domain}";
        WOODPECKER_ADMIN = builtins.concatStringsSep "," cfg.admin-users;
        # The agent and nginx connect to this address. Given a name such as localhost, the agent's gRPC
        # also asks DNS for the name's service configuration, which /etc/hosts can't answer, so it
        # couldn't connect while DNS wasn't answering.
        WOODPECKER_GRPC_ADDR = "127.0.0.1:${toString cfg.grpc-port}";
      };
      environmentFile = "/preserve/woodpecker/woodpecker-combined-secrets.txt";
    };

    # The server runs as a dynamic user, whose state systemd keeps under /var/lib/private. The
    # agent is stopped with it, since it can do nothing while the server is stopped.
    services.backups.sources.woodpecker = {
      paths = ["/var/lib/private/woodpecker-server"];
      units = ["woodpecker-server.service" "woodpecker-agent-docker-agent.service"];
    };

    services.woodpecker-agents = {
      agents = {
        docker-agent = {
          enable = true;
          extraGroups = ["docker"];
          environment = {
            WOODPECKER_SERVER = "127.0.0.1:${toString cfg.grpc-port}";
            WOODPECKER_BACKEND = "docker";
          };
          environmentFile = ["/preserve/woodpecker/woodpecker-combined-secrets.txt"];
        };
      };
    };

    systemd.services.woodpecker-secret = {
      description = "ensure woodpecker secrets are in place";
      wantedBy = ["multi-user.target" "woodpecker-server.service" "woodpecker-agent-docker-agent.service"];
      # Gitea's container writes the OAuth credentials which this waits for. It starts at boot by
      # itself, so this doesn't start it too, which would undo stopping it on purpose.
      after = ["container@gitea.service"];
      before = ["woodpecker-server.service" "woodpecker-agent-docker-agent.service"];
      script = builtins.readFile ./secrets.sh;
      serviceConfig = {
        Restart = "no";
        Type = "oneshot";
        User = "root";
      };
      environment = {
        OPENSSL = "${pkgs.openssl}/bin/openssl";
      };
    };

    services.nginx.virtualHosts."${cfg.subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}/";
        recommendedProxySettings = true;
        extraConfig = ''
          proxy_redirect off;
          proxy_http_version 1.1;
          proxy_buffering off;
          proxy_set_header X-Forwarded-For $remote_addr;
          proxy_set_header X-Forwarded-Proto $scheme;
        '';
      };
    };

    services.nginx.virtualHosts."${cfg.agent-subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        extraConfig = ''
          grpc_pass grpc://127.0.0.1:${toString cfg.grpc-port};
        '';
      };
    };
  };
}
