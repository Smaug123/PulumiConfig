# Boots the example server in a VM and checks, from a second VM on its network, that every virtual
# host answers over HTTPS from a running backend. The server's public interface is addressed by the
# digitalocean-networking module from example/droplet.json, so the test also checks that module.
#
# Certificates can't be issued without the internet, so nginx serves the self-signed ones which the
# ACME module creates while it waits for real ones. The secrets have exactly secrets.json's keys,
# with made-up values, encrypted in the VM to a key generated there.
{
  pkgs,
  modules,
}: let
  lib = pkgs.lib;
  droplet = lib.importJSON ./droplet.json;
  serverIPv4 = droplet.public.ipv4.address;
  serverIPv6 = droplet.public.ipv6.address;
  # Every address the droplet description gives the public interface, as `ip` prints it.
  expectedAddresses = let
    p = droplet.public;
    cidr = a: "${a.address}/${toString a.prefixLength}";
  in
    ["inet ${cidr p.ipv4}"]
    ++ lib.optional (p.anchorIPv4 != null) "inet ${cidr p.anchorIPv4}"
    ++ lib.optional (p.ipv6 != null) "inet6 ${cidr p.ipv6}";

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

  secretsJson = pkgs.writeText "secrets.json" (builtins.toJSON testSecrets);
in
  pkgs.testers.runNixOSTest ({nodes, ...}: let
    cfg = nodes.server;
    domain = cfg.services.nginx-config.domain;
    containers = builtins.attrNames cfg.containers;
    s = cfg.services;
    # A service's site, from its own subdomain and domain settings, as the service builds it.
    siteOf = service: "${service.subdomain}.${service.domain}";
    virtualHosts = builtins.attrNames s.nginx.virtualHosts;

    # The sites which the example's services should serve, taken from the services' own settings
    # rather than from nginx's virtual hosts, so that a service which stops declaring its site fails
    # the test rather than dropping out of it. Whether each is proxied comes from here too, for the
    # same reason: a service whose site stopped passing requests to it would otherwise count as a
    # site serving files.
    expectedFileSites = [domain webroot (siteOf s.apps-config)];
    expectedProxiedSites =
      map siteOf [
        s.radicale-container
        s.gitea-container
        s.miniflux-container
        s.woodpecker-config
        s.grafana-container
        s.puregym-container
        s.robocop-container
        s.onatrain-container
      ]
      ++ ["${s.woodpecker-config.agent-subdomain}.${s.woodpecker-config.domain}"];
    missingSites = builtins.filter (site: !(builtins.elem site virtualHosts)) (expectedFileSites ++ expectedProxiedSites);

    # The containers which the example's services should run, likewise not taken from the
    # configuration under test.
    expectedContainers = ["gitea" "grafana" "miniflux" "onatrain" "prometheus" "puregym" "radicale" "robocop" "syncthing"];
    missingContainers = builtins.filter (c: !(builtins.elem c containers)) expectedContainers;

    # localhost serves nginx's status page to Prometheus, and isn't a site.
    sites = builtins.filter (name: name != "localhost") virtualHosts;
    # onatrain's server fetches the list of stations from National Rail before it listens, and exits
    # if it can't, which it can't without the internet. Its site must still be answered by its own
    # virtual host, which must try to reach it, but the attempt is expected to fail.
    offlineSites = [(siteOf s.onatrain-container)];
    # Every site must be one of the expected ones, so that the test says what each should do.
    unexpectedSites = builtins.filter (site: !(builtins.elem site (expectedFileSites ++ expectedProxiedSites))) sites;
    webroot = "${s.nginx-config.webrootSubdomain}.${domain}";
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

      # Records which virtual host answered each request and whether nginx got a response from a
      # backend, neither of which the test can see from outside: a request for a site which nginx
      # doesn't serve over HTTPS goes to its default virtual host, and nginx's own error pages have
      # no upstream status. Each probe sends an X-Probe header, so that the test reads the line for
      # that request.
      services.nginx.appendHttpConfig = ''
        log_format probe '$http_x_probe $server_name $status $upstream_status';
        access_log /var/log/nginx/probe.log probe;
      '';

      # age's output differs on every run, so the key and ciphertext are made here rather than in the
      # store, which keeps the test's derivations reproducible.
      systemd.services.example-secrets = {
        description = "Encrypt the test's secrets to a new age key";
        requiredBy = ["json-secrets.service"];
        before = ["json-secrets.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [pkgs.age];
        script = ''
          (umask 077 && age-keygen -o /etc/age-key.txt)
          age -r "$(age-keygen -y /etc/age-key.txt)" -o /etc/secrets.json.age ${secretsJson}
        '';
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

    testScript = assert lib.assertMsg (missingSites == []) "sites the example's services should serve, but nginx doesn't: ${toString missingSites}";
    assert lib.assertMsg (missingContainers == []) "containers the example's services should run, but don't: ${toString missingContainers}";
    assert lib.assertMsg (unexpectedSites == []) "sites the test doesn't list as serving files or proxied: ${toString unexpectedSites}"; ''
      import json

      sites = json.loads('${builtins.toJSON sites}')
      proxied_sites = set(json.loads('${builtins.toJSON expectedProxiedSites}'))
      offline_sites = set(json.loads('${builtins.toJSON offlineSites}'))
      containers = json.loads('${builtins.toJSON containers}')

      start_all()

      with subtest("secrets decrypt"):
          server.wait_for_unit("json-secrets.service")
          readable = server.succeed("find /run/secrets -mindepth 1 -perm /o=rwx").split()
          assert readable == [], f"secrets which every user can read: {readable}"

      with subtest("containers start"):
          for c in containers:
              server.wait_for_unit(f"container@{c}.service")

      with subtest("the public interface gets the droplet's addresses"):
          server.wait_for_unit("network-addresses-public.service")
          addresses = server.succeed("ip -o addr show dev public")
          for expected in json.loads('${builtins.toJSON expectedAddresses}'):
              assert f" {expected} " in addresses, f"public lacks {expected}:\n{addresses}"

      server.wait_for_unit("nginx.service")
      client.wait_for_unit("network-addresses-eth1.service")

      with subtest("the website is served over IPv4 and IPv6"):
          for address in ["${serverIPv4}", "[${serverIPv6}]"]:
              client.wait_until_succeeds(
                  f"curl --fail --silent --insecure --resolve '${webroot}:443:{address}' "
                  + "https://${webroot}/ | grep -F 'An example site'",
                  timeout=120,
              )

      # Each site must be answered by its own virtual host. A site which passes requests to a backend
      # must get a response from it: any status from 200 to 499 will do, since a 401 or a redirect to
      # sign in still shows the backend is up, but nginx must have an upstream status, so that its
      # own error pages don't count. A site which serves files or redirects must answer with a 2xx
      # or 3xx. All sites are polled together, so that a failure
      # reports every site which isn't answering.
      with subtest("every site's backend answers"):
          import time
          import uuid

          def probe(site: str) -> str:
              probe_id = uuid.uuid4().hex
              exit_code, output = client.execute(
                  f"curl --silent --insecure --max-time 10 --header 'X-Probe: {probe_id}' "
                  + "--output /dev/null --write-out '%{http_code}' "
                  + f"--resolve '{site}:443:${serverIPv4}' https://{site}/",
                  timeout=30,
              )
              if exit_code != 0:
                  return f"no response (curl exited {exit_code})"
              status = int(output)
              # The upstream status is last because it can have several values, such as "502, 200"
              # when nginx retried another of the backend's addresses.
              logged = server.succeed(
                  f"awk -v id={probe_id} '$1 == id {{ $1 = \"\"; print }}' /var/log/nginx/probe.log",
                  timeout=30,
              ).strip().split(maxsplit=2)
              server_name, upstream = (logged[0], logged[2]) if len(logged) == 3 else ("", "")
              if server_name != site:
                  return f"status {status}, answered by {server_name or 'no logged virtual host'}"
              if site in offline_sites:
                  return "ok" if upstream not in ("", "-") else f"status {status}, no upstream attempted"
              if site in proxied_sites:
                  # The last status is from the backend which answered; nginx can turn a backend's
                  # failure into a page of its own with an error_page, so the status the client sees
                  # isn't enough.
                  final = upstream.split(",")[-1].strip()
                  ok = 200 <= status < 500 and final.isdigit() and 200 <= int(final) < 500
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
