# Boots the example server in a VM and checks, from a second VM on its network, that every virtual
# host answers over HTTPS from a running backend. The server's public interface is addressed by the
# digitalocean-networking module from example/droplet.json, so the test also checks that module.
#
# Certificates can't be issued without the internet, so nginx serves the self-signed ones which the
# ACME module creates while it waits for real ones. The secrets are secrets.json's placeholders,
# encrypted to a key generated at build time.
{
  pkgs,
  modules,
}: let
  droplet = pkgs.lib.importJSON ./droplet.json;
  serverIPv4 = droplet.public.ipv4.address;
  serverIPv6 = droplet.public.ipv6.address;

  secrets = pkgs.runCommand "example-secrets" {nativeBuildInputs = [pkgs.age];} ''
    mkdir $out
    age-keygen -o $out/age-key.txt
    age -r "$(age-keygen -y $out/age-key.txt)" -o $out/secrets.json.age ${../secrets.json}
  '';
in
  pkgs.testers.runNixOSTest ({nodes, ...}: let
    cfg = nodes.server;
    domain = cfg.services.nginx-config.domain;
    containers = builtins.attrNames cfg.containers;
    notSites = [
      # localhost serves nginx's status page to Prometheus, and isn't a site.
      "localhost"
      # onatrain's server fetches the list of stations from National Rail before it listens, and
      # exits if it can't, which it can't without the internet.
      "${cfg.services.onatrain-container.subdomain}.${domain}"
    ];
    sites = builtins.filter (name: !(builtins.elem name notSites)) (builtins.attrNames cfg.services.nginx.virtualHosts);
  in {
    name = "example-server";

    nodes.server = {
      config,
      lib,
      ...
    }: {
      imports = modules;

      virtualisation.memorySize = 6144;
      virtualisation.cores = 4;
      virtualisation.diskSize = 8192;

      # One NIC, on the test network, which stands in for the droplet's public interface. The test
      # driver chooses its MAC from the VLAN and the node's number.
      virtualisation.interfaces.public.vlan = 1;
      services.digitalocean-networking.droplet.public.mac = lib.mkForce (
        "52:54:00:12:01:" + lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString config.virtualisation.test.nodeNumber))
      );

      environment.etc."age-key.txt" = {
        source = "${secrets}/age-key.txt";
        mode = "0400";
      };
      environment.etc."secrets.json.age" = {
        source = "${secrets}/secrets.json.age";
        mode = "0400";
      };
    };

    # A machine on the server's subnet, at the address the server uses as its gateway.
    nodes.client = {
      virtualisation.vlans = [1];
      networking.interfaces.eth1 = {
        ipv4.addresses = [
          {
            address = droplet.public.ipv4.gateway;
            prefixLength = droplet.public.ipv4.prefixLength;
          }
        ];
        ipv6.addresses = [
          {
            address = droplet.public.ipv6.gateway;
            prefixLength = droplet.public.ipv6.prefixLength;
          }
        ];
      };
    };

    testScript = ''
      import json

      sites = json.loads('${builtins.toJSON sites}')
      containers = json.loads('${builtins.toJSON containers}')

      start_all()

      with subtest("secrets decrypt"):
          server.wait_for_unit("json-secrets.service")

      with subtest("containers start"):
          for c in containers:
              server.wait_for_unit(f"container@{c}.service")

      with subtest("the public interface gets the droplet's addresses"):
          server.wait_for_unit("network-addresses-public.service")
          server.succeed("ip -4 addr show dev public | grep -F 'inet ${serverIPv4}/'")
          server.succeed("ip -6 addr show dev public | grep -F 'inet6 ${serverIPv6}/'")

      server.wait_for_unit("nginx.service")
      client.wait_for_unit("network-addresses-eth1.service")

      with subtest("the website is served over IPv4 and IPv6"):
          for address in ["${serverIPv4}", "[${serverIPv6}]"]:
              client.wait_until_succeeds(
                  f"curl --fail --silent --insecure --resolve 'www.${domain}:443:{address}' "
                  + "https://www.${domain}/ | grep -F 'An example site'",
                  timeout=120,
              )

      # A site whose backend is down answers 502 or 504; an error from the backend itself, such as a
      # 401 or a redirect to sign in, still shows the backend is up. All sites are polled together,
      # so that a failure reports every site which isn't answering.
      with subtest("every site's backend answers"):
          import time

          def status(site: str) -> int:
              # curl prints 000 when it gets no HTTP response at all.
              return int(client.succeed(
                  "curl --silent --insecure --output /dev/null --write-out '%{http_code}' "
                  + f"--resolve '{site}:443:${serverIPv4}' https://{site}/ || true"
              ))

          pending = set(sites)
          deadline = time.monotonic() + 300
          while pending and time.monotonic() < deadline:
              pending = {site for site in pending if not 200 <= status(site) < 500}
              time.sleep(5)
          assert not pending, f"sites without a working backend: { {site: status(site) for site in sorted(pending)} }"
    '';
  })
