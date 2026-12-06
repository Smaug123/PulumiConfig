{
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.services.json-secrets;

  deployScript =
    pkgs.writers.writePython3Bin "deploy-secrets"
    {libraries = ps: [ps.bcrypt];}
    (builtins.readFile ./deploy-secrets.py);

  # The units which read the secrets. They start after the secrets are written, and those which are
  # running restart whenever the secrets are written again, so that none keeps an old value.
  consumers =
    lib.optionals config.services.gitea-container.enable [
      "container@gitea.service"
    ]
    ++ lib.optionals config.services.miniflux-container.enable [
      "miniflux-db-password.service"
      "container@miniflux.service"
    ]
    ++ lib.optionals config.services.woodpecker-config.enable [
      "woodpecker-secret.service"
      "woodpecker-server.service"
      "woodpecker-agent-docker-agent.service"
    ]
    ++ lib.optionals config.services.radicale-container.enable [
      "container@radicale.service"
    ]
    ++ lib.optionals config.services.puregym-container.enable [
      "container@puregym.service"
    ]
    ++ lib.optionals config.services.robocop-container.enable [
      "container@robocop.service"
    ]
    ++ lib.optionals config.services.onatrain-container.enable [
      "container@onatrain.service"
    ]
    ++ lib.optionals config.services.grafana-container.enable [
      "container@grafana.service"
    ]
    ++ lib.optionals config.services.prometheus-container.enable [
      "container@prometheus.service"
    ]
    ++ lib.optionals config.services.syncthing-container.enable [
      "container@syncthing.service"
    ];
in {
  options.services.json-secrets = {
    enable = lib.mkEnableOption "JSON-based secrets management";

    encryptedSecretsFile = lib.mkOption {
      type = lib.types.path;
      default = /etc/secrets.json.age;
      description = "Path to the age-encrypted secrets JSON file";
    };

    ageKeyFile = lib.mkOption {
      type = lib.types.path;
      default = /etc/age-key.txt;
      description = "Path to the age private key for decryption";
    };

    secretsDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets";
      description = "Directory where decrypted secrets are placed";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.json-secrets = {
      description = "Decrypt secrets from JSON";
      wantedBy = ["multi-user.target"];
      before = consumers;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.concatStringsSep " " [
          "${deployScript}/bin/deploy-secrets"
          (toString cfg.encryptedSecretsFile)
          "--age-binary"
          "${pkgs.age}/bin/age"
          "--key-file"
          (toString cfg.ageKeyFile)
          "--secrets-dir"
          cfg.secretsDir
        ];
        # Without --no-block this would wait for the consumers, which wait for this unit to start.
        # systemctl fails when it's given no units, as on a server which only backs up.
        ExecStartPost = lib.mkIf (consumers != []) "${pkgs.systemd}/bin/systemctl --no-block try-restart ${lib.escapeShellArgs consumers}";
      };
    };

    systemd.services.miniflux-db-password = lib.mkIf config.services.miniflux-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services.woodpecker-secret = lib.mkIf config.services.woodpecker-config.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@gitea" = lib.mkIf config.services.gitea-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@radicale" = lib.mkIf config.services.radicale-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@miniflux" = lib.mkIf config.services.miniflux-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@puregym" = lib.mkIf config.services.puregym-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@robocop" = lib.mkIf config.services.robocop-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@onatrain" = lib.mkIf config.services.onatrain-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@grafana" = lib.mkIf config.services.grafana-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@prometheus" = lib.mkIf config.services.prometheus-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
    systemd.services."container@syncthing" = lib.mkIf config.services.syncthing-container.enable {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };
  };
}
