# Boots the example server in a VM and checks, from a second VM on its network, that every virtual
# host answers over HTTPS from a running backend. The server's public interface is addressed by the
# digitalocean-networking module from example/droplet.json, so the test also checks that module.
#
# Certificates can't be issued without the internet, so nginx serves the self-signed ones which the
# ACME module creates while it waits for real ones. The secrets have exactly secrets.json's keys,
# with made-up values, encrypted to a key generated at build time.
{
  pkgs,
  modules,
}: let
  lib = pkgs.lib;
  droplet = lib.importJSON ./droplet.json;
  serverIPv4 = droplet.public.ipv4.address;
  serverIPv6 = droplet.public.ipv6.address;

  # secrets.json's values are all "...", which some services refuse, so each key gets a value of a
  # form most services accept, and the rest get values of the form they need.
  template = lib.importJSON ../secrets.json;
  madeUp = service: key:
    if lib.hasSuffix "email" key
    then "${service}@example.com"
    else "${service}-${lib.replaceStrings ["_"] ["-"] key}-placeholder";
  overrides = {
    robocop.github_app_id = "1";
    robocop.target_github_user_id = "1";
    # Miniflux reads this as an environment file.
    miniflux.admin_password = "ADMIN_USERNAME=admin\nADMIN_PASSWORD=miniflux-placeholder\n";
  };
  # An override for a key which secrets.json lacks would hide that it's missing.
  unknownOverrides = lib.concatLists (lib.mapAttrsToList (service: keys:
    map (key: "${service}.${key}") (lib.filter (key: !(template ? ${service}.${key})) (lib.attrNames keys)))
  overrides);
  testSecrets = assert lib.assertMsg (unknownOverrides == []) "overrides for keys which secrets.json lacks: ${toString unknownOverrides}";
    lib.mapAttrs (service: keys:
      if service == "_ownership"
      then keys
      else lib.mapAttrs (key: _: overrides.${service}.${key} or (madeUp service key)) keys)
    template;

  secrets = pkgs.runCommand "example-secrets" {nativeBuildInputs = [pkgs.age];} ''
    mkdir $out
    age-keygen -o $out/age-key.txt
    age -r "$(age-keygen -y $out/age-key.txt)" -o $out/secrets.json.age ${pkgs.writeText "secrets.json" (builtins.toJSON testSecrets)}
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
    # A site which passes requests to a backend, as opposed to serving files or redirecting.
    proxies = name:
      lib.any (location: location.proxyPass != null || lib.hasInfix "grpc_pass" location.extraConfig)
      (lib.attrValues cfg.services.nginx.virtualHosts.${name}.locations);
    proxiedSites = builtins.filter proxies sites;
  in {
    name = "example-server";

    nodes.server = {lib, ...}: {
      imports = modules;

      virtualisation.memorySize = 6144;
      virtualisation.cores = 4;
      virtualisation.diskSize = 8192;

      # One NIC, on the test network, with the droplet's public MAC, standing in for its public
      # interface. It's attached with QEMU's own flags rather than through virtualisation.vlans or
      # virtualisation.interfaces, because the test driver would then name it itself, and the
      # digitalocean-networking module's renaming would go untested. The test driver connects VLAN
      # 1's switch to $QEMU_VDE_SOCKET_1.
      virtualisation.vlans = lib.mkForce [];
      virtualisation.qemu.options = [
        "-device virtio-net-pci,netdev=public,mac=${droplet.public.mac}"
        ''-netdev vde,id=public,sock="$QEMU_VDE_SOCKET_1"''
      ];

      # Records whether nginx got a response from a backend, which the test can't see from outside:
      # nginx's own error pages have no upstream status.
      services.nginx.appendHttpConfig = ''
        log_format probe '$host $status $upstream_status';
        access_log /var/log/nginx/probe.log probe;
      '';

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
      proxied_sites = set(json.loads('${builtins.toJSON proxiedSites}'))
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

      # A site which passes requests to a backend must get a response from it: any status below 500
      # will do, since a 401 or a redirect to sign in still shows the backend is up, but nginx must
      # have an upstream status, so that its own error pages don't count. A site which serves files
      # or redirects must answer with a 2xx or 3xx. All sites are polled together, so that a failure
      # reports every site which isn't answering.
      with subtest("every site's backend answers"):
          import time

          def probe(site: str) -> str:
              # curl prints 000 when it gets no HTTP response at all.
              status = int(client.succeed(
                  "curl --silent --insecure --max-time 10 --output /dev/null --write-out '%{http_code}' "
                  + f"--resolve '{site}:443:${serverIPv4}' https://{site}/ || true",
                  timeout=30,
              ))
              if site in proxied_sites:
                  upstream = server.succeed(
                      f"awk -v h={site} '$1 == h {{ last = $3 }} END {{ print last }}' /var/log/nginx/probe.log",
                      timeout=30,
                  ).strip()
                  ok = status < 500 and upstream not in ("", "-")
                  return "ok" if ok else f"status {status}, upstream status {upstream or 'none'}"
              return "ok" if 200 <= status < 400 else f"status {status}"

          # The containers' journals don't reach the console, so print the logs of units which have
          # failed or haven't finished starting, from the host and from every container.
          def print_failures(machine_flag: str) -> None:
              print(server.execute(
                  f"for u in $(systemctl {machine_flag} list-units --all --plain --no-legend "
                  + "--state=failed,activating,auto-restart,deactivating | cut -d' ' -f1); do "
                  + f"echo \"== {machine_flag} $u\"; journalctl {machine_flag} -u \"$u\" -n 40 --no-pager; done"
              )[1])

          failures = {site: "not probed" for site in sites}
          deadline = time.monotonic() + 300
          while failures and time.monotonic() < deadline:
              results = {site: probe(site) for site in failures}
              failures = {site: result for site, result in results.items() if result != "ok"}
              if failures:
                  time.sleep(5)
          if failures:
              print_failures("")
              for c in containers:
                  print_failures(f"-M {c}")
          assert not failures, f"sites without a working backend: {failures}"
    '';
  })
