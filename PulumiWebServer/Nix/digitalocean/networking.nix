# Static networking for a DigitalOcean droplet, which gets no DHCP for its public addresses. The
# droplet's interfaces come from provision/provision.py, which reads them from the droplet's
# metadata:
#
#   services.digitalocean-networking.droplet = lib.importJSON ./droplet.json;
#
# The interfaces are named `public` and `private` (the VPC) by their MAC addresses. The names lie
# outside the kernel's ethN namespace, so a rename can't collide with a name the kernel gave the other
# interface. The module passes the public name to the container modules as `primaryInterface`.
# Nothing here uses the VPC, so `private` gets its name but no address.
#
# Interfaces are only renamed when they appear, so moving a running droplet onto this module from
# other interface names (such as nixos-infect's eth0) needs `nixos-rebuild boot` and a reboot, not a
# switch, which would remove the old interface's addresses and wait for a `public` interface that
# doesn't exist yet. deploy.sh switches.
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

    _module.args.primaryInterface = "public";

    systemd.network.links =
      {
        "10-public" = {
          matchConfig.PermanentMACAddress = public.mac;
          linkConfig.Name = "public";
        };
      }
      // lib.optionalAttrs (private != null) {
        "10-private" = {
          matchConfig.PermanentMACAddress = private.mac;
          linkConfig.Name = "private";
        };
      };

    networking = {
      # Every address is static. useDHCP also covers networkd's catch-all DHCP for unconfigured
      # interfaces, such as `private`.
      useDHCP = false;
      dhcpcd.enable = false;
      defaultGateway = {
        address = public.ipv4.gateway;
        interface = "public";
      };
      defaultGateway6 = lib.mkIf (public.ipv6 != null) {
        address = public.ipv6.gateway;
        interface = "public";
      };
      interfaces.public = {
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
  };
}
