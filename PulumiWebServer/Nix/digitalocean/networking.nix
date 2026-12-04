# Static networking for a DigitalOcean droplet, which gets no DHCP for its public addresses. The
# droplet's interfaces come from provision/provision.py, which reads them from the droplet's
# metadata:
#
#   services.digitalocean-networking.droplet = lib.importJSON ./droplet.json;
#
# The public interface is named eth0, and the private (VPC) one, if any, eth1. Nothing here uses
# the VPC, so eth1 gets its name but no address.
{
  lib,
  config,
  ...
}: let
  cfg = config.services.digitalocean-networking;
  address = lib.types.submodule {
    options = {
      address = lib.mkOption {type = lib.types.str;};
      prefixLength = lib.mkOption {type = lib.types.ints.between 0 128;};
      gateway = lib.mkOption {type = lib.types.str;};
    };
  };
  interface = lib.types.submodule {
    options = {
      mac = lib.mkOption {type = lib.types.strMatching "[0-9a-f]{2}(:[0-9a-f]{2}){5}";};
      ipv4 = lib.mkOption {type = address;};
      ipv6 = lib.mkOption {
        type = lib.types.nullOr address;
        default = null;
      };
      anchorIPv4 = lib.mkOption {
        type = lib.types.nullOr address;
        default = null;
        description = lib.mdDoc "The address DigitalOcean routes a reserved IP's traffic to";
      };
    };
  };
  public = cfg.droplet.public;
  private = cfg.droplet.private;
  withoutGateway = a: {inherit (a) address prefixLength;};
in {
  options.services.digitalocean-networking = {
    enable = lib.mkEnableOption (lib.mdDoc "static networking for a DigitalOcean droplet");
    droplet = lib.mkOption {
      type = lib.types.submodule {
        options = {
          public = lib.mkOption {type = interface;};
          private = lib.mkOption {
            type = lib.types.nullOr interface;
            default = null;
          };
        };
      };
      description = lib.mdDoc "The droplet's network interfaces, as provision/provision.py writes them";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        # DigitalOcean's metadata names a resolver only reachable over the VPC, which this doesn't
        # configure, so the configuration has to choose one.
        assertion = config.networking.nameservers != [];
        message = "digitalocean-networking: set networking.nameservers; the droplet gets none from DHCP";
      }
    ];

    networking = {
      usePredictableInterfaceNames = false;
      dhcpcd.enable = false;
      defaultGateway = public.ipv4.gateway;
      defaultGateway6 = lib.mkIf (public.ipv6 != null) public.ipv6.gateway;
      interfaces.eth0 = {
        ipv4.addresses = [(withoutGateway public.ipv4)] ++ lib.optional (public.anchorIPv4 != null) (withoutGateway public.anchorIPv4);
        ipv6.addresses = lib.optional (public.ipv6 != null) (withoutGateway public.ipv6);
        ipv4.routes = [
          {
            address = public.ipv4.gateway;
            prefixLength = 32;
          }
        ];
        ipv6.routes = lib.optional (public.ipv6 != null) {
          address = public.ipv6.gateway;
          prefixLength = 128;
        };
      };
    };

    services.udev.extraRules =
      ''
        ATTR{address}=="${public.mac}", NAME="eth0"
      ''
      + lib.optionalString (private != null) ''
        ATTR{address}=="${private.mac}", NAME="eth1"
      '';
  };
}
