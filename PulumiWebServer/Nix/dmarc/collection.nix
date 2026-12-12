{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.dmarc-collection;
  state = "/var/lib/dmarc-collection";
in {
  options.services.dmarc-collection = {
    enable = lib.mkEnableOption "read-only collection of DMARC reports for offline review";
    maildir = lib.mkOption {
      # A runtime directory. A Nix path literal would copy private mail into the store.
      type = lib.types.strMatching "/[a-zA-Z0-9._+/-]+";
      example = "/srv/dmarc/Maildir";
      description = "Dedicated local Maildir with new and cur readable by the dmarc-collection group.";
    };
    retentionDays = lib.mkOption {
      type = lib.types.ints.between 1 36500;
      default = 90;
      description = "How long to keep review copies, measured from the original file modification time.";
    };
    maxBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512 * 1024 * 1024;
      description = "Maximum total message bytes in the published review archive.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.dmarc-collection = {};
    users.users.dmarc-collection = {
      isSystemUser = true;
      group = "dmarc-collection";
    };

    # Deliberately a manual oneshot. There is no evidence here establishing who sent a report.
    systemd.services.dmarc-collection = {
      description = "Collect local DMARC reports for private review";
      unitConfig.RequiresMountsFor = cfg.maildir;
      serviceConfig = {
        Type = "oneshot";
        User = "dmarc-collection";
        Group = "dmarc-collection";
        StateDirectory = "dmarc-collection";
        StateDirectoryMode = "0700";
        UMask = "0077";
        ExecStart = lib.escapeShellArgs [
          "${pkgs.python3}/bin/python3"
          "-I"
          "${./collect.py}"
          cfg.maildir
          state
          (toString cfg.retentionDays)
          (toString cfg.maxBytes)
        ];
        ReadOnlyPaths = [cfg.maildir];
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        PrivateNetwork = true;
        PrivateDevices = true;
        PrivateTmp = true;
      };
    };
  };
}
