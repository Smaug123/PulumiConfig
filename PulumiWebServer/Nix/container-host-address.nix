# The host's address on its containers' private network links. NixOS puts it on the host's end of a
# container's link only once that container has booted, so a host service which listens on it would
# fail to start before then. Such services list themselves in neededBy, and the address is put on
# loopback before they start.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.container-host-address;
in {
  options.services.container-host-address = {
    address = lib.mkOption {
      type = lib.types.str;
      default = "192.168.100.1";
      readOnly = true;
      description = lib.mdDoc "The host's address on its containers' private network links";
    };
    neededBy = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["postgresql.service"];
      description = lib.mdDoc "Host units which use the address, and so start only once it's on the host";
    };
  };

  config = lib.mkIf (cfg.neededBy != []) {
    systemd.services.container-host-address = {
      description = "Put the containers' host address on loopback";
      wantedBy = ["multi-user.target"];
      before = cfg.neededBy;
      requiredBy = cfg.neededBy;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.iproute2}/bin/ip address replace ${cfg.address}/32 dev lo
      '';
    };
  };
}
