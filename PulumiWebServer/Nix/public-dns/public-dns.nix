# The public DNS records the server needs: an A and an AAAA record for each name it serves, and any
# CNAMEs. This module only computes them, as config.services.public-dns.records, for a tool outside
# the server to apply; it changes nothing on the server itself.
{
  lib,
  config,
  ...
}: let
  cfg = config.services.public-dns;
  inZone = name: name == cfg.zone || lib.hasSuffix ".${cfg.zone}" name;
  # nginx's virtual hosts, except the status page's `localhost`.
  servedNames = lib.remove "localhost" (lib.attrNames config.services.nginx.virtualHosts);
  # A name in `cnames` gets its CNAME instead of addresses.
  addressNames = lib.subtractLists (lib.attrNames cfg.cnames) (lib.unique (servedNames ++ cfg.extraNames));
  record = name: type: content: {
    inherit name type content;
    ttl = 60;
    proxied = false;
  };
in {
  options.services.public-dns = {
    enable = lib.mkEnableOption (lib.mdDoc "computing the server's public DNS records");
    zone = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "The DNS zone which holds the records; every name must lie inside it";
    };
    ipv4 = lib.mkOption {
      type = lib.types.str;
      example = "192.0.2.1";
      description = lib.mdDoc "The server's public IPv4 address";
    };
    ipv6 = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      example = "2001:db8::1";
      description = lib.mdDoc "The server's public IPv6 address; if null, there are no AAAA records";
    };
    extraNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["syncthing.example.com"];
      description = lib.mdDoc "Fully-qualified names to point at the server, in addition to nginx's virtual hosts";
    };
    cnames = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      example = {"www.example.com" = "example.com";};
      description = lib.mdDoc "Fully-qualified names to make CNAMEs, each mapped to its target";
    };
    records = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf (lib.types.oneOf [lib.types.str lib.types.int lib.types.bool]));
      readOnly = true;
      description = lib.mdDoc "The computed records, sorted by name and then type";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all inZone servedNames;
        message = "public-dns: these nginx virtual hosts lie outside the zone ${cfg.zone}: ${toString (lib.filter (n: !inZone n) servedNames)}";
      }
      {
        assertion = lib.all inZone (cfg.extraNames ++ lib.attrNames cfg.cnames);
        message = "public-dns: these names lie outside the zone ${cfg.zone}: ${toString (lib.filter (n: !inZone n) (cfg.extraNames ++ lib.attrNames cfg.cnames))}";
      }
    ];

    services.public-dns.records =
      lib.sort (a: b: a.name < b.name || (a.name == b.name && a.type < b.type))
      (lib.concatMap (name: [(record name "A" cfg.ipv4)] ++ lib.optional (cfg.ipv6 != null) (record name "AAAA" cfg.ipv6)) addressNames
        ++ lib.mapAttrsToList (name: target: record name "CNAME" target) cfg.cnames);
  };
}
