# Boots the example server in a VM and checks, from a second VM on its network, that every virtual
# host answers over HTTPS from a running backend. The server's public interface is addressed by the
# digitalocean-networking module from example/droplet.json, so the test also checks that module.
#
# Certificates can't be issued without the internet, so nginx serves the self-signed ones which the
# ACME module creates while it waits for real ones. The secrets are vm-harness.nix's.
{
  pkgs,
  modules,
}: let
  lib = pkgs.lib;
  harness = import ./vm-harness.nix {inherit pkgs;};
  inherit (harness) droplet testSecrets;
  # An image for a pipeline step, since the VM can't pull one: a shell, as Woodpecker's steps need.
  stepImage = pkgs.dockerTools.buildImage {
    name = "woodpecker-test-step";
    tag = "latest";
    copyToRoot = pkgs.buildEnv {
      name = "step-root";
      paths = [pkgs.busybox];
      pathsToLink = ["/bin"];
    };
  };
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

    # The services whose data the example backs up, and the data which a writable bind mount gives a
    # container but which isn't worth restoring. Every other writable bind mount must be backed up,
    # so that a service which starts keeping data somewhere new can't be left out of the backups
    # unnoticed.
    expectedBackupSources = ["gitea" "miniflux" "radicale" "syncthing" "woodpecker"];
    missingBackupSources = builtins.filter (name: !(s.backups.sources ? ${name})) expectedBackupSources;
    notBackedUp = [
      # Metrics, and Grafana's sessions and preferences: its dashboards are in the configuration.
      "/preserve/prometheus"
      "/preserve/grafana"
    ];
    backedUp = lib.concatMap (source: source.paths) (lib.attrValues s.backups.sources);
    writableMounts = lib.concatMap (container:
      lib.mapAttrsToList (mountPoint: mount:
        if mount.hostPath != null
        then mount.hostPath
        else mountPoint) (lib.filterAttrs (_: mount: !mount.isReadOnly) container.bindMounts)) (lib.attrValues cfg.containers);
    unbackedMounts = builtins.filter (path: !(builtins.elem path (backedUp ++ notBackedUp))) writableMounts;

    # The example asks for Let's Encrypt's staging server, so that trying it out can't use up the
    # production server's rate limits. Every certificate must come from there.
    productionCerts = builtins.attrNames (lib.filterAttrs (_: cert: cert.server != "https://acme-staging-v02.api.letsencrypt.org/directory") cfg.security.acme.certs);

    # The services which read the secrets: the containers which a secret is mounted into, and the
    # services on the host which systemd passes a secret to with LoadCredential.
    secretReaders =
      map (c: "container@${c}.service") (builtins.filter (c:
        lib.any (from: lib.hasPrefix "${s.json-secrets.secretsDir}/" from) (lib.mapAttrsToList (mountPoint: mount:
          if mount.hostPath != null
          then mount.hostPath
          else mountPoint)
        cfg.containers.${c}.bindMounts))
      containers)
      ++ map (name: "${name}.service") (lib.attrNames (lib.filterAttrs (_: service:
        lib.any (credential: lib.hasInfix ":${s.json-secrets.secretsDir}/" credential)
        (lib.toList (service.serviceConfig.LoadCredential or [])))
      cfg.systemd.services));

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
      imports = modules ++ [harness.server];

      virtualisation.memorySize = 6144;
      # The store image holds only the system's closure, and the pipeline subtest needs these.
      virtualisation.additionalPaths = [stepImage pkgs.woodpecker-cli];

      services.puregym-container.authUrl = "http://${droplet.public.ipv4.gateway}:8080/connect/token";
      services.puregym-container.apiUrl = "http://${droplet.public.ipv4.gateway}:8080/api";
      virtualisation.cores = 4;
      virtualisation.diskSize = 8192;
      systemd.tmpfiles.rules = ["d /preserve/masked-check 0755 root root -"];

      # Data which the backup covers, written by a unit which the configuration masks, so that
      # nothing may start it: a restore must leave it stopped.
      services.backups.sources.masked-check = {
        paths = ["/preserve/masked-check"];
        units = ["masked-check.service"];
      };
      systemd.services.masked-check = {
        enable = false;
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/true";
      };

      # Records which virtual host answered each request and whether nginx got a response from a
      # backend, neither of which the test can see from outside: a request for a site which nginx
      # doesn't serve over HTTPS goes to its default virtual host, and nginx's own error pages have
      # no upstream status. Each probe sends an X-Probe header, so that the test reads the line for
      # that request.
      services.nginx.appendHttpConfig = ''
        log_format probe '$http_x_probe $server_name $status $upstream_status';
        access_log /var/log/nginx/probe.log probe;
      '';
    };

    # A machine on the server's subnet, at the address the server uses as its gateway.
    nodes.client = {
      imports = [harness.client];
      services.restic.server = {
        enable = true;
        extraFlags = ["--no-auth"];
      };
      # PureGym's API, which the PureGym server reaches as it would the internet.
      systemd.services.puregym-stand-in = {
        wantedBy = ["multi-user.target"];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python ${./puregym-stand-in.py} ${lib.escapeShellArgs [testSecrets.puregym.email testSecrets.puregym.pin "8080"]}";
      };
      networking.firewall.allowedTCPPorts = [8000 8080];
    };

    testScript = assert lib.assertMsg (missingSites == []) "sites the example's services should serve, but nginx doesn't: ${toString missingSites}";
    assert lib.assertMsg (missingContainers == []) "containers the example's services should run, but don't: ${toString missingContainers}";
    assert lib.assertMsg (unexpectedSites == []) "sites the test doesn't list as serving files or proxied: ${toString unexpectedSites}";
    assert lib.assertMsg (missingBackupSources == []) "services whose data the example should back up, but doesn't: ${toString missingBackupSources}";
    assert lib.assertMsg (unbackedMounts == []) "writable bind mounts which nothing backs up: ${toString unbackedMounts}";
    assert lib.assertMsg (productionCerts == []) "certificates which don't come from Let's Encrypt's staging server: ${toString productionCerts}"; ''
      import itertools
      import json
      import shlex
      import urllib.parse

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

      # Each container has ranges of host UIDs and GIDs of its own, apart from the host's and every
      # other container's, so that none of its users, root included, is a user on the host or in
      # another container. Its files on disk keep the host's ownership, which an ID-mapped mount
      # translates, rather than being changed to that range; and as seen from inside, the store is
      # still root's, as sudo requires of its plugins, and root can still write its own Nix state.
      with subtest("no container's users are the host's"):
          ranges: dict[str, list[tuple[int, int, str]]] = {"uid": [(0, 65536, "the host")], "gid": [(0, 65536, "the host")]}
          for c in containers:
              leader = server.succeed(f"machinectl show {c} --property=Leader --value").strip()
              for kind, kind_ranges in ranges.items():
                  mapping = [line.split() for line in server.succeed(f"cat /proc/{leader}/{kind}_map").splitlines()]
                  assert len(mapping) == 1 and mapping[0][0] == "0", f"{c}'s {kind} map is {mapping}"
                  [[_, outside, length]] = mapping
                  kind_ranges.append((int(outside), int(outside) + int(length), c))
              owner = server.succeed(f"stat --format=%u /var/lib/nixos-containers/{c}/etc").strip()
              assert owner == "0", f"{c}'s files were given to host UID {owner}"
              status, output = server.execute(
                  f"systemd-run --machine={c} --wait --pipe --quiet -- /bin/sh -c "
                  + "'test ! -e /run/wrappers/bin/sudo || /run/wrappers/bin/sudo -n /run/current-system/sw/bin/true 2>&1'"
              )
              assert status == 0, f"sudo in {c} failed: {output}"
              server.succeed(f"systemd-run --machine={c} --wait --pipe --quiet -- /bin/sh -c 'test -L /nix/var/nix/gcroots/booted-system'")
          for kind, intervals in ranges.items():
              ordered = sorted(intervals)
              for (_, end, first), (start, _, second) in itertools.pairwise(ordered):
                  assert end <= start, f"{first} and {second} share host {kind}s from {start}"

      # systemd can't start a unit whose file it can't use, and refuses a whole systemctl command
      # which names one, so no unit on the host or in any container may have such a file.
      with subtest("every unit's file is one systemd can use"):
          def unusable_units(machine_flag: str) -> list[str]:
              return server.succeed(
                  f"systemctl {machine_flag} list-units --all --plain --no-legend "
                  + "--state=bad-setting,error | cut -d' ' -f1"
              ).split()

          unusable = {flag or "host": unusable_units(flag) for flag in [""] + [f"-M {c}" for c in containers]}
          unusable = {machine: units for machine, units in unusable.items() if units}
          assert not unusable, f"units whose files systemd can't use: {unusable}"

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

          # Once every backend answers, requesting each site again mustn't make nginx log an error. A
          # proxy which tries an address where nothing listens still gets an answer from the next
          # address, so only its error shows it.
          cursor = server.succeed(
              "journalctl --unit=nginx.service --lines=0 --show-cursor --quiet | sed -n 's/^-- cursor: //p'"
          ).strip()
          results = {site: probe(site) for site in sites if site not in offline_sites}
          assert all(result == "ok" for result in results.values()), f"sites which stopped answering: {results}"
          server.succeed("journalctl --sync")
          errors = [
              line
              for line in server.succeed(
                  f"journalctl --unit=nginx.service --after-cursor={shlex.quote(cursor)} --output=cat"
              ).splitlines()
              if "[error]" in line
          ]
          assert not errors, f"nginx's errors while every site answered: {errors}"

      # Grafana shows a panel whose type it lacks as an error, so every panel of every dashboard
      # which it has loaded must be of a type it has.
      with subtest("every dashboard's panels are of types Grafana has"):
          grafana = "http://192.168.100.7:${toString s.grafana-container.port}/api"
          curl_grafana = "curl --fail --silent --user \"admin:$(cat /run/secrets/grafana_admin_password)\""
          # Grafana loads the provisioned dashboards after it starts serving.
          server.wait_until_succeeds(
              f"test \"$({curl_grafana} '{grafana}/search?type=dash-db' | ${pkgs.jq}/bin/jq length)\" "
              + "-eq \"$(ls /etc/grafana-dashboards/*.json | wc -l)\"",
              timeout=300,
          )

          def grafana_get(path: str):
              return json.loads(server.succeed(f"{curl_grafana} '{grafana}{path}'"))

          def panels(panel_list: list[dict]) -> list[dict]:
              # A row holds its collapsed panels.
              return [q for p in panel_list for q in [p] + panels(p.get("panels", []))]

          panel_types = {plugin["id"] for plugin in grafana_get("/plugins?type=panel")}
          missing = [
              (found["title"], panel.get("title"), panel["type"])
              for found in grafana_get("/search?type=dash-db")
              for panel in panels(grafana_get(f"/dashboards/uid/{found['uid']}")["dashboard"]["panels"])
              # Rows are part of Grafana itself rather than a panel plugin.
              if panel["type"] != "row" and panel["type"] not in panel_types
          ]
          assert not missing, f"panels of types Grafana lacks, as (dashboard, panel, type): {missing}"

      # A panel whose datasource Grafana lacks shows no data.
      with subtest("every datasource which the dashboards use exists"):
          def datasource_uids(x: object) -> set[str]:
              uids: set[str] = set()
              if isinstance(x, dict):
                  ref = x.get("datasource")
                  if isinstance(ref, dict) and "uid" in ref:
                      uids.add(ref["uid"])
                  for v in x.values():
                      uids |= datasource_uids(v)
              elif isinstance(x, list):
                  for v in x:
                      uids |= datasource_uids(v)
              return uids

          # Grafana's own datasources, which nothing provisions.
          built_in = {"grafana", "-- Grafana --", "-- Mixed --", "-- Dashboard --"}
          existing = {datasource["uid"] for datasource in grafana_get("/datasources")}
          missing_datasources = sorted(
              (found["title"], uid)
              for found in grafana_get("/search?type=dash-db")
              for uid in datasource_uids(grafana_get(f"/dashboards/uid/{found['uid']}")["dashboard"])
              if uid not in built_in and uid not in existing
          )
          assert not missing_datasources, (
              f"datasources which dashboards use but Grafana lacks, as (dashboard, uid): {missing_datasources}"
          )

      # Grafana logs only to its container's journal, whose size is capped. Files of its own aren't,
      # and a crash loop once filled them at about 200 MB every five and a half hours.
      with subtest("Grafana logs to the journal, not to files of its own"):
          log_files = server.succeed("find /preserve/grafana -path '*/log/*' -type f").split()
          assert not log_files, f"Grafana wrote log files: {log_files}"
          server.succeed("journalctl --machine=grafana --unit=grafana --no-pager | grep -q 'logger='")

      # The agent can only run pipelines once it has connected to the server, which records when it
      # last heard from each agent.
      with subtest("the Woodpecker agent connects to the server"):
          # The server writes to its database as it runs, so sqlite3 waits for its lock rather than
          # failing at once.
          agents_query = "${pkgs.sqlite}/bin/sqlite3 -cmd '.timeout 30000' /var/lib/private/woodpecker-server/woodpecker.sqlite"
          # Fails at once, rather than by timing out, if the server keeps agents some other way.
          server.succeed(f"{agents_query} 'SELECT last_contact FROM agents LIMIT 0'")
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT COUNT(*) FROM agents WHERE last_contact > 0')\" -gt 0",
              timeout=120,
          )

      # A deploy which changes only the server restarts it alone, and the agent must carry on.
      with subtest("the Woodpecker agent reconnects after the server restarts"):
          restarted = int(server.succeed("date +%s"))
          server.succeed("systemctl restart woodpecker-server")
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -gt {restarted}",
              timeout=120,
          )

      # A deploy, or going live, can start the agent and the server together, and the server can take
      # a while to answer. The agent must wait for it, rather than give up and fail the deploy.
      with subtest("the Woodpecker agent waits for a server which is slow to start"):
          agent = "woodpecker-agent-docker-agent"
          server.succeed(f"systemctl stop {agent} woodpecker-server")
          server.succeed(f"systemctl start {agent}")
          invocation = server.succeed(f"systemctl show --property=InvocationID --value {agent}").strip()
          # Longer than Woodpecker's default patience of five tries, two seconds apart.
          server.sleep(30)
          server.require_unit_state(agent, "active")
          started = int(server.succeed("date +%s"))
          server.succeed("systemctl start woodpecker-server")
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -ge {started}",
              timeout=120,
          )
          now = server.succeed(f"systemctl show --property=InvocationID --value {agent}").strip()
          assert now == invocation, "the agent gave up waiting for the server, and systemd started it again"

      # While the agent waits for the server, it must still stop promptly when asked, as backups and
      # deploys ask it to, rather than make systemd wait out its stop timeout and kill it.
      with subtest("the Woodpecker agent stops promptly while it waits for the server"):
          agent = "woodpecker-agent-docker-agent"
          server.succeed(f"systemctl stop {agent} woodpecker-server")
          server.succeed(f"systemctl start {agent}")
          server.sleep(15)
          server.require_unit_state(agent, "active")
          before = float(server.succeed("date +%s.%N"))
          server.succeed(f"systemctl stop {agent}")
          took = float(server.succeed("date +%s.%N")) - before
          assert took < 20, f"stopping the agent while it waited for the server took {took:.0f} seconds"
          result = server.succeed(f"systemctl show --property=Result --value {agent}").strip()
          assert result == "success", f"the agent stopped with result {result}"
          started = int(server.succeed("date +%s"))
          server.succeed(f"systemctl start woodpecker-server {agent}")
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -ge {started}",
              timeout=120,
          )

      # Pipelines run whatever their images and commands do, so the Docker which the agent drives
      # mustn't be root, nor share users with the host or any container; and it must still run them.
      with subtest("Woodpecker's Docker isn't root, and runs a pipeline"):
          agent = "woodpecker-agent-docker-agent"
          environment = server.succeed(f"systemctl show --property=Environment --value {agent}").split()
          docker_hosts = [e.split("=", 1)[1] for e in environment if e.startswith("WOODPECKER_BACKEND_DOCKER_HOST=")]
          docker_host = docker_hosts[0] if docker_hosts else "unix:///var/run/docker.sock"
          socket = docker_host.removeprefix("unix://")
          daemons = server.succeed("ps -o uid= -o pid= -C dockerd || true").split("\n")
          root_daemons = [line for line in daemons if line.split() and line.split()[0] == "0"]
          assert not root_daemons, f"Docker runs as root: {root_daemons}"
          socket_owner = server.succeed(f"stat --format=%u {socket}").strip()
          assert socket_owner != "0", f"the agent's Docker socket {socket} is root's"
          server.fail("test -S /run/docker.sock")

          # The daemon's own range of host UIDs and GIDs is apart from the host's and the containers'.
          [daemon_pid] = [line.split()[1] for line in daemons if line.split()]
          for kind, kind_ranges in ranges.items():
              mapping = [line.split() for line in server.succeed(f"cat /proc/{daemon_pid}/{kind}_map").splitlines()]
              # Root in the daemon's namespace is the daemon's own user, which is a host user.
              subordinate = [(int(outside), int(outside) + int(length)) for inside, outside, length in mapping if inside != "0"]
              assert subordinate, f"Docker's {kind} map is {mapping}"
              kind_ranges.extend((start, end, "Woodpecker's Docker") for start, end in subordinate)
          for kind, intervals in ranges.items():
              ordered = sorted(intervals)
              for (_, end, first), (start, _, second) in itertools.pairwise(ordered):
                  assert end <= start, f"{first} and {second} share host {kind}s from {start}"

          # A pipeline step, through Woodpecker's Docker backend, on the agent's daemon, as its user.
          user = server.succeed(f"systemctl show --property=User --value {agent}").strip() or "root"
          workflow = (
              "skip_clone: true\n"
              + "steps:\n"
              + "  - name: greet\n"
              + "    image: woodpecker-test-step:latest\n"
              + "    commands:\n"
              + "      - echo pipeline-ran-in-rootless-docker\n"
          )
          repo = "/tmp/woodpecker-test-repo"
          server.succeed(f"mkdir -p {repo} && printf %s {shlex.quote(workflow)} > {repo}/.woodpecker.yaml && chown -R {user} {repo}")
          as_agent = f"runuser -u {user} -- env DOCKER_HOST={docker_host}"
          server.succeed(f"{as_agent} ${pkgs.docker}/bin/docker load --input ${stepImage}")
          # Without systemd's driver, rootless Docker has no cgroup driver, so it can't enforce a
          # step's resource limits; the configuration refuses them for that reason.
          driver = server.succeed(f"{as_agent} ${pkgs.docker}/bin/docker info --format '{{{{.CgroupDriver}}}}'").strip()
          assert driver == "none", f"Woodpecker's Docker has cgroup driver {driver}"
          output = server.succeed(
              f"cd {repo} && {as_agent} HOME={repo} ${lib.getExe pkgs.woodpecker-cli} exec --backend-engine docker .woodpecker.yaml 2>&1"
          )
          assert "pipeline-ran-in-rootless-docker" in output, output

      # If Docker fails to start, the agent must still start once Docker has been put right, rather
      # than its start being dropped as Docker's dependant. Docker itself starts again and again
      # until it succeeds, so the test waits for one failure, rather than for it to stay failed.
      # Meanwhile the agent mustn't register with the server: it can't keep the ID the server gives
      # it, so each registration it couldn't follow through would stay behind as an agent.
      with subtest("Woodpecker's agent starts once its Docker recovers from a failed start"):
          home = server.succeed(f"getent passwd {user} | cut -d: -f6").strip()
          data_root = f"{home}/.local/share/docker"
          server.succeed("systemctl stop woodpecker-agent-docker-agent woodpecker-docker")
          agents_before = int(server.succeed(f"{agents_query} 'SELECT COUNT(*) FROM agents'"))
          server.succeed(f"mv {data_root} {data_root}.aside && touch {data_root}")
          cursor = server.succeed(
              "journalctl --unit=woodpecker-docker --lines=0 --show-cursor --quiet | sed -n 's/^-- cursor: //p'"
          ).strip()
          server.execute("systemctl start woodpecker-agent-docker-agent")
          server.wait_until_succeeds(
              f"journalctl --unit=woodpecker-docker --after-cursor={shlex.quote(cursor)} | grep -q 'Failed with result'",
              timeout=120,
          )
          server.succeed(f"rm {data_root} && mv {data_root}.aside {data_root}")
          recovered = int(server.succeed("date +%s"))
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -gt {recovered}",
              timeout=180,
          )
          server.require_unit_state(agent, "active")
          agents_after = int(server.succeed(f"{agents_query} 'SELECT COUNT(*) FROM agents'"))
          assert agents_after == agents_before + 1, (
              f"the server has {agents_after - agents_before} more agents, where only the running one should be new"
          )

      # The daemon's range of host IDs is its own: if anything else claims part of it, the daemon
      # refuses to start, rather than share host IDs with it.
      with subtest("Woodpecker's Docker refuses a host ID range it would share"):
          server.succeed("systemctl stop woodpecker-agent-docker-agent woodpecker-docker")
          uid = server.succeed(f"id -u {user}").strip()
          [own] = [line for line in server.succeed("cat /etc/subuid").splitlines() if line.startswith(f"{user}:")]
          _, start, count = own.split(":")
          start, count = int(start), int(count)
          intruding = f"intruder:x:{start + 5}:{start + 5}::/var/empty:/run/current-system/sw/bin/nologin"
          # Each is a file, and what it becomes; the daemon must refuse to start with any of them.
          cases = {
              f"{file}: another's range overlapping the daemon's": (file, f"cat /tmp/saved && echo intruder:{start + count - 1}:10")
              for file in ["/etc/subuid", "/etc/subgid"]
          } | {
              # The daemon's range is exactly one, so a second of its own, listed first, is refused too.
              f"{file}: a second range for the daemon's user": (file, f"echo {user}:100000:10 && cat /tmp/saved")
              for file in ["/etc/subuid", "/etc/subgid"]
          } | {
              # As is one given by the daemon's numeric UID, which newuidmap accepts as well as its name.
              f"{file}: a second range for the daemon's numeric UID": (file, f"echo {uid}:100000:10 && cat /tmp/saved")
              for file in ["/etc/subuid", "/etc/subgid"]
          } | {
              # The configuration can't rule these out on its own: NixOS keeps an existing account's ID
              # even if the configuration asks for another.
              "/etc/passwd: a host user with an ID in the range": ("/etc/passwd", f"cat /tmp/saved && echo {shlex.quote(intruding)}"),
              "/etc/passwd: a host user whose primary group ID is in the range": (
                  "/etc/passwd",
                  f"cat /tmp/saved && echo {shlex.quote(f'intruder:x:4242:{start + 5}::/var/empty:/run/current-system/sw/bin/nologin')}",
              ),
              "/etc/group: a host group with an ID in the range": ("/etc/group", f"cat /tmp/saved && echo intruder:x:{start + 5}:"),
          }
          # Only the daemon's own check failing counts as its refusal. So systemd's limit on starts in
          # quick succession is reset before each, as otherwise that limit would refuse the later ones.
          unrefused = []
          for name, (file, contents) in cases.items():
              server.succeed(f"cp {file} /tmp/saved && ({contents}) > {file}")
              server.succeed("systemctl reset-failed woodpecker-docker")
              status, _ = server.execute("systemctl start woodpecker-docker")
              result = server.succeed("systemctl show --property=Result --value woodpecker-docker").strip()
              # Stopping it also cancels the restart which systemd would otherwise make after a
              # refusal, which could start it once the file was put back.
              server.succeed("systemctl stop woodpecker-agent-docker-agent woodpecker-docker")
              server.succeed(f"cp /tmp/saved {file}")
              if status == 0 or result != "exit-code":
                  unrefused.append(f"{name} (start exited {status}, result {result})")
          server.succeed("systemctl reset-failed woodpecker-docker")
          server.succeed("systemctl start woodpecker-docker woodpecker-agent-docker-agent")
          assert not unrefused, f"Woodpecker's Docker's check didn't refuse: {'; '.join(unrefused)}"

      # The agent runs its pipelines on its Docker, so when that stops or restarts, so does the
      # agent, rather than taking work it can't run meanwhile.
      with subtest("restarting Woodpecker's Docker restarts its agent"):
          before = server.succeed(f"systemctl show --property=InvocationID --value {agent}").strip()
          restarted = int(server.succeed("date +%s"))
          server.succeed("systemctl restart woodpecker-docker")
          after = server.succeed(f"systemctl show --property=InvocationID --value {agent}").strip()
          assert after != before, "the agent ran on while its Docker restarted"
          server.wait_until_succeeds(
              f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -gt {restarted}",
              timeout=180,
          )

      # Settings can reach the agent from an environment file, which the configuration's checks
      # can't see. Before it registers with the server, the agent must refuse step limits which its
      # Docker can't enforce, by any of Woodpecker's names for them, a Docker other than its own,
      # which it would use in preference to the one its start checks, and a backend other than
      # Docker, which would run steps on the host; and it must fail, still before it registers, with
      # Docker settings which its backend can't use. But it must take settings it can honour.
      with subtest("Woodpecker's agent refuses settings from its environment which its Docker can't honour"):
          env_file = "/run/woodpecker-agent-test.env"
          drop_in = f"/run/systemd/system/{agent}.service.d/test-environment.conf"
          server.succeed(f"mkdir -p $(dirname {drop_in}) && printf '[Service]\\nEnvironmentFile={env_file}\\n' > {drop_in}")
          server.succeed("systemctl daemon-reload")
          refused = {
              "a step memory limit": "WOODPECKER_BACKEND_DOCKER_LIMIT_MEM=1073741824",
              "a step memory limit by Woodpecker's older name": "WOODPECKER_LIMIT_MEM=1073741824",
              "a step CPU quota by Woodpecker's older name": "WOODPECKER_LIMIT_CPU_QUOTA=50000",
              "a step CPU set of 0, which is the first CPU": "WOODPECKER_BACKEND_DOCKER_LIMIT_CPU_SET=0",
              "another Docker for the backend": "WOODPECKER_BACKEND_DOCKER_HOST=unix:///run/woodpecker-elsewhere.sock",
              "the local backend, which runs steps on the host": "WOODPECKER_BACKEND=local",
              "a Docker API version which its Docker doesn't have": "WOODPECKER_BACKEND_DOCKER_API_VERSION=1.10",
              "a certificate directory which doesn't exist": "WOODPECKER_BACKEND_DOCKER_CERT_PATH=/var/empty/none",
          }
          wrong = []
          for name, line in refused.items():
              server.succeed(f"systemctl stop {agent} && systemctl reset-failed {agent}")
              server.succeed(f"echo {shlex.quote(line)} > {env_file}")
              agents_before = int(server.succeed(f"{agents_query} 'SELECT COUNT(*) FROM agents'"))
              server.execute(f"systemctl start {agent}")
              # Long enough for an agent which had started to register, and less than systemd waits
              # before it tries a failed one again.
              server.sleep(10)
              result = server.succeed(f"systemctl show --property=Result --value {agent}").strip()
              registered = int(server.succeed(f"{agents_query} 'SELECT COUNT(*) FROM agents'")) - agents_before
              server.succeed(f"systemctl stop {agent}")
              if result != "exit-code" or registered != 0:
                  wrong.append(f"didn't refuse {name} (result {result}, {registered} registered)")
          # The size of a step's /dev/shm is a mount's, which Docker sets without cgroups; a limit of
          # 0, or an empty CPU set, is none. Woodpecker's own name for the API version, here empty for
          # the latest, takes precedence over Docker's.
          server.succeed(f"systemctl reset-failed {agent}")
          server.succeed(
              f"printf '%s\\n' WOODPECKER_BACKEND_DOCKER_LIMIT_SHM_SIZE=268435456 WOODPECKER_LIMIT_MEM=0 WOODPECKER_BACKEND_DOCKER_LIMIT_CPU_SET= WOODPECKER_BACKEND_DOCKER_API_VERSION= DOCKER_API_VERSION=1.10 > {env_file}"
          )
          started = int(server.succeed("date +%s"))
          status, _ = server.execute(f"systemctl start {agent}")
          if status == 0:
              server.wait_until_succeeds(
                  f"test \"$({agents_query} 'SELECT MAX(last_contact) FROM agents')\" -ge {started}",
                  timeout=120,
              )
          else:
              wrong.append("refused settings which its Docker can honour")
          server.succeed(f"systemctl stop {agent} && rm {drop_in} {env_file} && systemctl daemon-reload")
          server.succeed(f"systemctl reset-failed {agent} && systemctl start {agent}")
          assert not wrong, f"the agent {'; '.join(wrong)}"

      # On a fresh install, Gitea makes Woodpecker's OAuth credentials once it has started, however
      # long that takes. Starting Woodpecker before then must neither wait for them nor fail, and
      # Woodpecker must start once gitea-add-user has made them. Here gitea-add-user finds no
      # credentials, as on a fresh install, and makes a new application.
      with subtest("Woodpecker starts once Gitea has made its credentials, without waiting for them"):
          oauth_id_file = "/preserve/gitea/data/woodpecker-oauth-id"
          server.succeed("systemctl stop woodpecker-server container@gitea")
          server.succeed(f"rm {oauth_id_file} /preserve/gitea/data/woodpecker-oauth-secret")
          # timeout exits 124 if the start is still waiting.
          start_status, start_output = server.execute("timeout 30 systemctl start woodpecker-server 2>&1")
          waiting = server.succeed("systemctl list-jobs --no-legend 'woodpecker*'").strip()
          state = server.succeed("systemctl show --property=ActiveState --value woodpecker-server").strip()
          assert (start_status, waiting, state) == (0, "", "inactive"), (
              f"starting Woodpecker without Gitea's credentials exited {start_status} ({start_output.strip()!r}), "
              + f"left Woodpecker {state}, and left these jobs: {waiting!r}"
          )
          server.succeed("systemctl start container@gitea")
          server.wait_until_succeeds(f"test -s {oauth_id_file}", timeout=300)
          server.wait_until_succeeds("systemctl is-active woodpecker-server", timeout=120)

      # Woodpecker sends people to sign in at Gitea with the OAuth client which Gitea made for it,
      # which the previous subtest has just replaced.
      with subtest("Woodpecker signs in through Gitea's current OAuth client"):
          client_id = server.succeed(f"cat {oauth_id_file}").strip()
          # The server has only just started, and may not be listening yet.
          location = server.wait_until_succeeds(
              "curl --silent --output /dev/null --write-out '%{redirect_url}' "
              + "http://127.0.0.1:${toString s.woodpecker-config.port}/authorize",
              timeout=60,
          )
          query = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query)
          assert query.get("client_id") == [client_id], f"Woodpecker sends people to {location!r}, not to client {client_id}"

      # domain-expiry looks the dates up once a day, and also soon after boot, so that a fresh machine
      # doesn't go without them for a day. It can't reach the registries here, so it need only start.
      with subtest("domain-expiry looks up the dates soon after boot"):
          server.wait_until_succeeds(
              "test \"$(systemctl show --property=InactiveExitTimestampMonotonic --value domain-expiry)\" -gt 0",
              timeout=180,
          )

      # Miniflux keeps its data in the host's PostgreSQL. Whenever its container starts, Miniflux must
      # reach the database first time: systemd would start it again after a failure, but each failure
      # is noise which hides real ones. It must reach the database again after PostgreSQL restarts.
      with subtest("Miniflux reaches its database first time whenever its container starts"):
          miniflux_me = "curl --fail --silent http://admin:miniflux-placeholder@192.168.100.9:${toString s.miniflux-container.port}/v1/me"
          for start in ["the server's boot", "a restart", "another restart"]:
              if start != "the server's boot":
                  server.succeed("systemctl restart container@miniflux")
              server.wait_until_succeeds(miniflux_me, timeout=300)
              restarts = server.succeed("systemctl -M miniflux show --property=NRestarts --value miniflux").strip()
              assert restarts == "0", f"after {start}, systemd started Miniflux again {restarts} times"
          server.succeed("systemctl restart postgresql")
          server.wait_until_succeeds(miniflux_me, timeout=60)

      # Puts data into each backed-up service, backs it up, and then does what reinstalling the
      # server would: deletes the data and starts the services afresh, so that they make new, empty
      # data of their own. Restoring must replace that with what was backed up.
      with subtest("a restore brings back what was backed up"):
          # Woodpecker's server writes to its database as it runs, so sqlite3 waits for its lock
          # rather than failing at once.
          sqlite = "${pkgs.sqlite}/bin/sqlite3 -cmd '.timeout 30000'"
          gitea_data = "/preserve/gitea/data"
          gitea_api = "http://192.168.100.3:${toString s.gitea-container.port}/api/v1"
          miniflux_api = "http://admin:miniflux-placeholder@192.168.100.9:${toString s.miniflux-container.port}/v1"
          woodpecker_data = "/var/lib/private/woodpecker-server"
          woodpecker_db = f"{woodpecker_data}/woodpecker.sqlite"
          units = ["container@gitea", "container@miniflux", "container@radicale", "container@syncthing", "woodpecker-server", "woodpecker-agent-docker-agent"]
          markers = ["/preserve/radicale/data/backup-check", "/preserve/syncthing/backup-check"]
          created_after_backup = "/preserve/radicale/data/created-after-backup"
          restic = "backup-restic"
          unfinished_restore = "/var/lib/backup-restore-unfinished"

          def gitea_user_exists() -> bool:
              status = server.succeed(f"curl --silent --output /dev/null --write-out '%{{http_code}}' {gitea_api}/users/backup-check")
              assert status in ("200", "404"), f"Gitea answered {status} for a user"
              return status == "200"

          def miniflux_tables() -> list[str]:
              return server.succeed(
                  "runuser -u postgres -- psql --tuples-only --no-align --dbname=miniflux "
                  + "--command='SELECT tablename FROM pg_tables'"
              ).split()

          def miniflux_categories() -> list[str]:
              return [c["title"] for c in json.loads(server.succeed(f"curl --fail --silent {miniflux_api}/categories"))]

          def woodpecker_tables() -> list[str]:
              return server.succeed(f"{sqlite} {woodpecker_db} .tables").split()

          def scratch_databases() -> list[str]:
              return server.succeed(
                  "runuser -u postgres -- psql --tuples-only --no-align "
                  + "--command='SELECT datname FROM pg_database WHERE datname LIKE $$backup\\_%$$'"
              ).split()

          # Each unit's current run, which changes if it's stopped and started again.
          def invocations() -> dict[str, str]:
              return {
                  unit: server.succeed(f"systemctl show --property=InvocationID --value {unit}").strip()
                  for unit in units
              }

          # A restore which refuses must leave the data as it was and the services running.
          def assert_untouched() -> None:
              server.succeed(f"test -e {created_after_backup}")
              server.fail(f"test -e {unfinished_restore}")
              assert "created_after_backup" in miniflux_tables(), "a refused restore replaced Miniflux's database"
              assert scratch_databases() == [], f"a refused restore left databases behind: {scratch_databases()}"
              for unit in units:
                  server.require_unit_state(unit, "active")

          def wait_for_services() -> None:
              # Not wait_for_unit, which gives up on a unit which is inactive with nothing queued, as
              # Woodpecker's server is until Gitea has made its credentials.
              for unit in units:
                  server.wait_until_succeeds(f"systemctl is-active {unit}", timeout=300)
              server.wait_until_succeeds(f"curl --fail --silent {gitea_api}/version", timeout=300)
              server.wait_until_succeeds(f"curl --fail --silent {miniflux_api}/me", timeout=300)
              server.wait_until_succeeds(f"test -s {woodpecker_db}", timeout=300)
              # Woodpecker's agent exits if it can't reach the server soon after it starts, as while
              # the server waits for Gitea's credentials, and systemd starts it again 15 seconds later.
              # So being active isn't enough: it must have reached the server since that last started.
              server.wait_until_succeeds(
                  "started=$(date +%s --date=\"$(systemctl show --property=ActiveEnterTimestamp --value woodpecker-server)\") && "
                  + f"test \"$({sqlite} {woodpecker_db} \"SELECT COUNT(*) FROM agents WHERE last_contact >= $started\")\" -gt 0",
                  timeout=300,
              )
              server.require_unit_state("woodpecker-agent-docker-agent", "active")

          node_exporter = "http://${s.container-host-address.address}:${toString s.prometheus-container.node-exporter-port}/metrics"
          prometheus_api = "http://${s.prometheus-container.containerAddress}:${toString s.prometheus-container.port}/api/v1/query"
          jq = "${pkgs.jq}/bin/jq"

          # When the newest backup which finished without error captured the data, as node exporter
          # reports it, or None before any has.
          def backup_time() -> float | None:
              values = [
                  float(line.split()[1])
                  for line in server.succeed(f"curl --fail --silent {node_exporter}").splitlines()
                  if line.startswith("backup_last_success_timestamp_seconds ")
              ]
              assert len(values) <= 1, f"node exporter reports several backup times: {values}"
              return values[0] if values else None

          def prometheus_query(expr: str) -> list[dict]:
              return json.loads(server.succeed(
                  f"curl --fail --silent --get {prometheus_api} --data-urlencode {shlex.quote('query=' + expr)}"
              ))["data"]["result"]

          # The dashboard's panel for the backups' age, whose query must work on what's exported.
          dashboard = json.load(open("${../grafana/node.json}"))
          [backup_panel] = [p for p in dashboard["panels"] if p.get("title") == "Time since the last backup"]
          [backup_age_expr] = [t["expr"] for t in backup_panel["targets"]]

          # The test runs every backup itself.
          server.succeed("systemctl stop backup-data.timer")
          assert backup_time() is None, f"a backup time was reported before any backup: {backup_time()}"
          wait_for_services()
          server.succeed(
              f"runuser -u gitea -- env HOME=/tmp GITEA_WORK_DIR={gitea_data} ${pkgs.gitea}/bin/gitea "
              + f"--config {gitea_data}/custom/conf/app.ini admin user create --username backup-check "
              + "--password backup-check-password --email backup-check@example.com --must-change-password=false"
          )
          server.succeed(f"curl --fail --silent {miniflux_api}/categories --json '{{\"title\": \"backup-check\"}}'")
          server.succeed(f"{sqlite} {woodpecker_db} 'CREATE TABLE backup_check (x)'")
          # A table owned by a role which the restore below first finds missing.
          server.succeed(
              "runuser -u postgres -- psql --set=ON_ERROR_STOP=1 --dbname=miniflux "
              + "--command='CREATE ROLE backup_check_owner' "
              + "--command='CREATE TABLE backup_check_owned (x int)' "
              + "--command='ALTER TABLE backup_check_owned OWNER TO backup_check_owner'"
          )
          for marker in markers:
              server.succeed(f"echo backup-check > {marker}")

          def backup_refuses(reason: str) -> None:
              server.fail("systemctl start backup-data.service")
              server.succeed(
                  "journalctl _SYSTEMD_INVOCATION_ID=$(systemctl show --property=InvocationID --value backup-data.service) "
                  + f"| grep -F {shlex.quote(reason)}"
              )

          # A missing repository isn't made afresh by a backup, but must be created first.
          client.wait_for_unit("restic-rest-server.socket")
          backup_refuses("create it with backup-restic init")
          server.succeed(f"{restic} init")

          server.succeed("runuser -u postgres -- psql --command='COMMENT ON DATABASE miniflux IS $$backup-check$$'")
          backup_refuses("a comment or security labels of its own")
          server.succeed("runuser -u postgres -- psql --command='COMMENT ON DATABASE miniflux IS NULL'")
          # A restore makes a new database, which would have no connection limit.
          server.succeed("runuser -u postgres -- psql --command='ALTER DATABASE miniflux CONNECTION LIMIT 50'")
          backup_refuses("but restoring it would give")
          server.succeed("runuser -u postgres -- psql --command='ALTER DATABASE miniflux CONNECTION LIMIT -1'")
          assert backup_time() is None, f"a refused backup reported a backup time: {backup_time()}"

          backed_up_mtime = server.succeed(f"stat --format=%Y {markers[0]}").strip()
          before_backup = int(server.succeed("date +%s"))
          server.succeed("systemctl start backup-data.service")
          after_backup = int(server.succeed("date +%s"))
          first_backup_time = backup_time()
          assert first_backup_time is not None and before_backup <= first_backup_time <= after_backup, (
              f"the backup between {before_backup} and {after_backup} reported {first_backup_time}"
          )
          # Prometheus scrapes it, and the dashboard shows its age in hours.
          server.wait_until_succeeds(
              f"curl --fail --silent --get {prometheus_api} "
              + f"--data-urlencode 'query=backup_last_success_timestamp_seconds == {int(first_backup_time)}' "
              + f"| {jq} --exit-status '.data.result | length == 1'",
              timeout=300,
          )
          # Each result is the time at which Prometheus evaluated the query, and the value then.
          [(evaluated, age)] = [(float(r["value"][0]), float(r["value"][1])) for r in prometheus_query(backup_age_expr)]
          expected_age = (evaluated - first_backup_time) / 3600
          assert abs(age - expected_age) < 1e-6, f"the dashboard shows the backup's age as {age} hours, not {expected_age}"
          # Without its complete tag, the snapshot mustn't be restored as the latest, nor by naming it.
          # Changing a snapshot's tags gives it a new ID.
          def latest_snapshot() -> str:
              return json.loads(server.succeed(f"{restic} snapshots --json --tag ${s.backups.tag} latest"))[0]["id"]

          server.succeed(f"{restic} tag --remove complete {latest_snapshot()}")
          snapshot = latest_snapshot()
          for target in ["", snapshot]:
              refusal = server.fail(f"restore-backup {target} 2>&1")
              assert "no complete snapshot" in refusal, refusal
          server.succeed(f"{restic} tag --add complete {snapshot}")

          # A newer snapshot of other paths, tagged as if it were complete, mustn't be restored as
          # the latest, nor by naming it: it would empty the directories and put back nothing.
          server.succeed(f"{restic} backup --tag ${s.backups.tag} --tag complete /etc/hostname")
          other = json.loads(server.succeed(f"{restic} snapshots --json --path /etc/hostname latest"))[0]["id"]
          refusal = server.fail(f"restore-backup {other} 2>&1")
          assert "with its paths as configured now" in refusal, refusal

          # As if a backup had been killed with the services stopped: the next one must start them.
          server.succeed(f"systemctl stop {' '.join(units)}")
          server.succeed(f"printf '%s\\n' {' '.join(units)} > /run/backups-stopped-units && touch /run/backups-in-progress")
          server.succeed("systemctl start backup-data.service")
          wait_for_services()
          last_backup_time = backup_time()
          assert last_backup_time is not None and last_backup_time > first_backup_time, (
              f"a later backup reported {last_backup_time}, after {first_backup_time}"
          )

          # A repository on the server itself isn't a backup.
          repository = server.succeed("cat /run/secrets/backup_repository")
          for local in ["/var/lib/local-repository", "rclone:/var/lib/local-repository"]:
              server.succeed(f"echo {local} > /run/secrets/backup_repository")
              backup_refuses("the repository must be on another machine")
              server.fail("test -e /var/lib/local-repository")
          server.succeed(f"printf %s {repository} > /run/secrets/backup_repository")
          assert backup_time() == last_backup_time, f"a refused backup reported {backup_time()}"

          # While a backup or restore has stopped the services, or a restore didn't finish, nothing
          # may start them.
          server.succeed(f"systemctl stop {' '.join(units)}")
          for fence in ["/run/backups-in-progress", unfinished_restore]:
              server.succeed(f"touch {fence}")
              for unit in units:
                  server.fail(f"systemctl start {unit}")
              server.succeed(f"rm {fence}")
          server.succeed(f"find {gitea_data} /preserve/radicale/data /preserve/syncthing {woodpecker_data} -mindepth 1 -delete")
          server.succeed("runuser -u postgres -- dropdb miniflux")
          server.succeed("runuser -u postgres -- createdb --owner=miniflux miniflux")
          server.succeed("runuser -u postgres -- dropuser backup_check_owner")
          server.succeed(f"systemctl start {' '.join(units)}")
          wait_for_services()
          assert not gitea_user_exists(), "Gitea's user survived the deletion"
          assert "backup-check" not in miniflux_categories(), "Miniflux's category survived the deletion"
          assert "backup_check" not in woodpecker_tables(), "Woodpecker's table survived the deletion"

          # What the services make after the backup must not survive the restore either, even a
          # file with the same size and modification time as the one backed up.
          server.succeed(f"echo new > {created_after_backup}")
          server.succeed(f"echo BACKUP-CHECK > {markers[0]} && touch --date=@{backed_up_mtime} {markers[0]}")
          server.succeed("runuser -u postgres -- psql --dbname=miniflux --command='CREATE TABLE created_after_backup (x int)'")
          # New databases are made from template1 unless told otherwise.
          server.succeed("runuser -u postgres -- psql --dbname=template1 --command='CREATE TABLE in_template (x int)'")

          # These refusals come before the services need to stop, so they mustn't stop them.
          before = invocations()
          refusal = server.fail("restore-backup latest --dry-run 2>&1")
          assert "usage: restore-backup" in refusal, refusal
          assert_untouched()
          assert invocations() == before, "a restore which refused its arguments restarted services"

          # A dump which can't be restored here, for want of a role, must be found out before any
          # files are replaced, and while the services are still running.
          refusal = server.fail("restore-backup 2>&1")
          assert 'role "backup_check_owner" does not exist' in refusal, refusal
          assert_untouched()
          assert invocations() == before, "a restore stopped services before restoring the dumps"
          server.succeed("runuser -u postgres -- createuser backup_check_owner")

          # A filesystem mounted inside a path would have its contents deleted.
          server.succeed("mkdir /preserve/radicale/data/mounted && mount -t tmpfs none /preserve/radicale/data/mounted")
          refusal = server.fail("restore-backup 2>&1")
          assert "filesystems are mounted inside" in refusal, refusal
          assert_untouched()
          assert invocations() == before, "a restore stopped services before checking for mounts"
          server.succeed("umount /preserve/radicale/data/mounted && rmdir /preserve/radicale/data/mounted")

          # A session which survives Miniflux's stopping keeps its database from being replaced, and
          # so nothing may be replaced.
          server.succeed(
              "systemd-run --unit=idle-session runuser -u postgres -- "
              + "\"$(command -v psql)\" --dbname=miniflux --command='SELECT pg_sleep(3600)'"
          )
          server.wait_until_succeeds(
              "systemctl is-active idle-session && runuser -u postgres -- psql --tuples-only --no-align "
              + "--command=\"SELECT count(*) FROM pg_stat_activity WHERE datname = 'miniflux' AND query LIKE '%pg_sleep%'\" "
              + "| grep -qx 1",
              timeout=60,
          )
          refusal = server.fail("restore-backup 2>&1")
          assert "no file was replaced" in refusal, refusal
          assert_untouched()

          # As if a restore had stopped the services and started replacing data, and then the
          # server had rebooted: backups must refuse, and the services stay stopped until a restore
          # finishes, even one which replaces no file.
          server.succeed(f"systemctl stop {' '.join(units)} && touch {unfinished_restore}")
          backup_refuses("a restore didn't finish")
          refusal = server.fail("restore-backup 2>&1")
          assert "no file was replaced" in refusal, refusal
          server.succeed(f"test -e {unfinished_restore}")
          for unit in units:
              state = server.succeed(f"systemctl show --property=ActiveState --value {unit}").strip()
              assert state in ("inactive", "failed"), f"{unit} is {state}"

          # The session's server process doesn't notice its client is gone until pg_sleep ends.
          server.succeed("systemctl stop idle-session")
          server.succeed(
              "runuser -u postgres -- psql "
              + "--command=\"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'miniflux' AND query LIKE '%pg_sleep%'\""
          )

          # Restores which fail after replacing the databases, here because a file can't be deleted,
          # keep only the first set of databases they replaced: the data from before any restore.
          # Those which later attempts replace are only what an earlier attempt restored.
          chattr = "${pkgs.e2fsprogs}/bin/chattr"
          server.succeed(f"{chattr} +i {created_after_backup}")
          def tables(database: str) -> list[str]:
              return server.succeed(
                  f"runuser -u postgres -- psql --tuples-only --no-align --dbname={database} "
                  + "--command='SELECT tablename FROM pg_tables'"
              ).split()

          for _ in range(2):
              refusal = server.fail("restore-backup 2>&1")
              assert "may be partly replaced" in refusal, refusal
              left = scratch_databases()
              assert len(left) == 1 and left[0].startswith("backup_replaced_"), f"a failed restore left {left}"
          [kept_name] = scratch_databases()
          kept = tables(kept_name)
          assert "created_after_backup" in kept, f"the database kept isn't the one from before the restores: {kept}"
          server.succeed(f"{chattr} -i {created_after_backup}")

          # The restore which finishes starts every service, apart from any which the configuration
          # masks.
          server.succeed("restore-backup")
          load_state = server.succeed("systemctl show --property=LoadState --value masked-check").strip()
          assert load_state == "masked", f"masked-check is {load_state}, so this doesn't test a masked unit"
          server.require_unit_state("masked-check", "inactive")

          wait_for_services()
          assert gitea_user_exists(), "Gitea's user wasn't restored"
          assert "backup-check" in miniflux_categories(), f"Miniflux's category wasn't restored: {miniflux_categories()}"
          assert "backup_check" in woodpecker_tables(), f"Woodpecker's table wasn't restored: {woodpecker_tables()}"
          for marker in markers:
              server.succeed(f"grep -qx backup-check {marker}")
          server.fail(f"test -e {created_after_backup}")
          assert "created_after_backup" not in miniflux_tables(), "Miniflux kept a table which the backup lacks"
          assert "backup_check_owned" in miniflux_tables(), f"Miniflux's owned table wasn't restored: {miniflux_tables()}"
          assert "in_template" not in miniflux_tables(), "the restored database has template1's table"
          server.fail(f"test -e {unfinished_restore}")
          assert scratch_databases() == [], f"the restore left databases behind: {scratch_databases()}"
          # Neither the refused backup after the unfinished restore, nor any restore, is a backup.
          assert backup_time() == last_backup_time, f"the backup time changed to {backup_time()} without a backup"

          # A restore which finished but was killed before dropping the database it kept leaves that
          # behind, and it's older than the data since. A later restore which fails after replacing
          # the databases must keep the data from just before itself, not that.
          server.succeed(f"runuser -u postgres -- createdb {kept_name}")
          server.succeed(f"runuser -u postgres -- psql --dbname={kept_name} --command='CREATE TABLE stale (x int)'")
          server.succeed("runuser -u postgres -- psql --dbname=miniflux --command='CREATE TABLE before_second_restore (x int)'")
          server.succeed(f"{chattr} +i {markers[0]}")
          refusal = server.fail("restore-backup 2>&1")
          assert "may be partly replaced" in refusal, refusal
          assert scratch_databases() == [kept_name], f"the failed restore left {scratch_databases()}"
          kept = tables(kept_name)
          assert "before_second_restore" in kept and "stale" not in kept, f"the failed restore kept a database with {kept}"
          server.succeed(f"{chattr} -i {markers[0]}")
          server.succeed("restore-backup")
          wait_for_services()
          assert scratch_databases() == [], f"the restore left databases behind: {scratch_databases()}"

      # Starts a backup, which waits for the backups' lock before it looks at any unit. A backup is
      # ordered after the units it stops, so started later it would wait for any which was starting,
      # rather than find it so.
      def start_held_backup():
          server.succeed("systemd-run --collect --unit=hold-backups $(command -v flock) /run/backups.lock $(command -v sleep) infinity")
          server.wait_until_fails("flock --nonblock /run/backups.lock true", timeout=30)
          server.succeed("systemctl start --no-block backup-data.service")
          server.wait_until_succeeds(
              "systemctl show --property=ActiveState --value backup-data.service | grep -qx activating", timeout=30
          )

      # Lets the backup go on, and makes the file `gate` once it has noted which units to start
      # again, which it does before it makes /run/backups-in-progress. Returns the backup's result
      # and log.
      def release_backup(gate):
          stopping = f"systemctl stop hold-backups; until [ -e /run/backups-in-progress ]; do sleep 0.1; done; touch {gate}"
          server.succeed(f"timeout 120 sh -c {shlex.quote(stopping)}")
          server.wait_until_succeeds(
              "systemctl show --property=ActiveState --value backup-data.service | grep -qxE 'inactive|failed'", timeout=600
          )
          result = server.succeed("systemctl show --property=Result --value backup-data.service").strip()
          invocation = server.succeed("systemctl show --property=InvocationID --value backup-data.service").strip()
          return result, server.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={invocation} --output=cat")

      # The backups stop Woodpecker's agent along with its server, and the agent won't start while
      # its Docker is down. That mustn't cost the backup: it takes its snapshot, then fails, naming
      # the agent, which starts by itself once Docker is back.
      with subtest("a backup keeps its snapshot while Woodpecker's Docker can't start"):
          agent = "woodpecker-agent-docker-agent.service"
          gate = "/run/test-gate"
          # Docker fails every time, but not before the gate is there. Whenever it's started again,
          # the agent is stopped, with its start queued until Docker has started or failed. The
          # backup finds the agent in that state, inactive though it's due to start.
          drop_in = "/run/systemd/system/woodpecker-docker.service.d/test-fail-start.conf"
          fail_after_gate = f"until [ -e {gate} ]; do sleep 0.1; done; sleep 1; false"
          server.succeed(
              f"mkdir -p $(dirname {drop_in}) && printf '%s\\n' '[Service]' TimeoutStartSec=infinity \"ExecStartPre=/run/current-system/sw/bin/sh -c '{fail_after_gate}'\" > {drop_in}"
          )
          server.succeed("systemctl daemon-reload")
          server.require_unit_state(agent, "active")
          complete = f"{restic} snapshots --json --tag ${s.backups.tag},complete"
          snapshots_before = {s["id"] for s in json.loads(server.succeed(complete))}
          start_held_backup()
          server.succeed("systemctl restart --no-block woodpecker-docker")
          server.wait_until_succeeds(
              f"systemctl show --property=ActiveState --value {agent} | grep -qx inactive && systemctl list-jobs --no-legend {agent} | grep -qw start",
              timeout=60,
          )
          result, journal = release_backup(gate)
          new_snapshots = {s["id"] for s in json.loads(server.succeed(complete))} - snapshots_before
          # Docker is put right, and systemd's own next try starts it and the agent. The gate stays
          # until then, as a start which is under way may yet look for it.
          server.succeed(f"rm {drop_in} && systemctl daemon-reload")
          assert new_snapshots, f"the backup took no complete snapshot; its log was:\n{journal}"
          named = [line for line in journal.splitlines() if "didn't start again" in line and agent in line]
          assert result != "success" and named, f"the backup's result was {result}, without naming {agent}:\n{journal}"
          server.wait_until_succeeds(f"systemctl is-active --quiet {agent}", timeout=120)
          server.succeed(f"rm {gate}")
          wait_for_services()

      # When Docker restarts, the agent is stopping before its start is queued. A backup which begins
      # then must start it again too, as stopping it cancels the rest of its restart.
      with subtest("a backup starts Woodpecker's agent again if it found it restarting"):
          drop_in = f"/run/systemd/system/{agent}.d/test-slow-stop.conf"
          # Run as root, outside the agent's sandbox. The running agent takes this up at once.
          server.succeed(
              f"mkdir -p $(dirname {drop_in}) && printf '%s\\n' '[Service]' TimeoutStopSec=infinity \"ExecStop=+/run/current-system/sw/bin/sh -c 'until [ -e {gate} ]; do sleep 0.1; done'\" > {drop_in}"
          )
          server.succeed("systemctl daemon-reload")
          server.require_unit_state(agent, "active")
          start_held_backup()
          server.succeed("systemctl restart --no-block woodpecker-docker")
          server.wait_until_succeeds(
              f"systemctl show --property=ActiveState --value {agent} | grep -qx deactivating && systemctl list-jobs --no-legend {agent} | grep -qw restart",
              timeout=60,
          )
          result, journal = release_backup(gate)
          server.succeed(f"rm {drop_in} && systemctl daemon-reload")
          state = server.succeed(f"systemctl show --property=ActiveState --value {agent}").strip()
          server.succeed(f"rm {gate}")
          assert result == "success", f"the backup's result was {result}; its log was:\n{journal}"
          assert state == "active", f"the agent is {state} after the backup, which found it restarting"
          wait_for_services()

      # A unit which a backup stopped, and which then won't start again, mustn't lose the backup,
      # keep the other units stopped, nor stop later backups: the backup takes its snapshot, starts
      # what it can, and then fails, naming the unit, without counting as a backup which succeeded.
      with subtest("a backup finishes, then fails, when a unit it stopped won't start again"):
          broken = "container@radicale.service"
          others = ["container@syncthing.service", "container@gitea.service"]
          drop_in = f"/run/systemd/system/{broken}.d/test-fail-start.conf"
          # The running unit is unaffected until it next starts, which is when the backup starts it.
          server.succeed(
              f"mkdir -p $(dirname {drop_in}) && printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > {drop_in}"
          )
          server.succeed("systemctl daemon-reload")
          server.require_unit_state(broken, "active")
          complete = f"{restic} snapshots --json --tag ${s.backups.tag},complete"
          snapshots_before = {s["id"] for s in json.loads(server.succeed(complete))}
          time_before = backup_time()
          status, _ = server.execute("systemctl start backup-data.service")
          invocation = server.succeed("systemctl show --property=InvocationID --value backup-data.service").strip()
          journal = server.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={invocation} --output=cat")
          new_snapshots = {s["id"] for s in json.loads(server.succeed(complete))} - snapshots_before
          time_after = backup_time()
          unstarted = [unit for unit in others if server.execute(f"systemctl is-active --quiet {unit}")[0] != 0]
          leftover = server.execute("test -e /run/backups-stopped-units")[0] == 0
          server.succeed(f"rm {drop_in} && systemctl daemon-reload && systemctl reset-failed {broken} && systemctl start {broken}")
          assert status != 0, "the backup succeeded though a unit it stopped didn't start again"
          assert new_snapshots, f"the backup took no complete snapshot; its log was:\n{journal}"
          assert time_after == time_before, f"the backup reported success, at {time_after}"
          # systemctl names the unit too, so it must be on the line of the backup's own message.
          named = [line for line in journal.splitlines() if "didn't start again" in line and broken in line]
          assert named, f"the backup's failure didn't name {broken}:\n{journal}"
          assert not unstarted, f"these didn't start again after the backup: {unstarted}"
          assert not leftover, "the backup left its list of stopped units, which the next would start first"
          wait_for_services()
          server.succeed("systemctl start backup-data.service")

      # If systemd never took the request to start a unit, the unit is stopped but hasn't failed, so
      # nothing would start it again but the backups' list of stopped units. The backup must fail and
      # leave the list, for the next to start the unit from. Here systemd refuses the request.
      with subtest("a unit whose start systemd refused is started by the next backup"):
          drop_in = f"/run/systemd/system/{broken}.d/test-refuse-start.conf"
          server.succeed(f"printf '[Unit]\\nRefuseManualStart=yes\\n' > {drop_in} && systemctl daemon-reload")
          server.require_unit_state(broken, "active")
          server.fail("systemctl start backup-data.service")
          state = server.succeed(f"systemctl show --property=ActiveState --value {broken}").strip()
          assert state == "inactive", f"{broken} is {state}, so this doesn't test a refused start"
          server.succeed(f"rm {drop_in} && systemctl daemon-reload")
          server.succeed("systemctl start backup-data.service")
          server.require_unit_state(broken, "active")
          wait_for_services()

      # Before the server is replaced, final-backup stops the services and backs up their data for
      # the last time. A scheduled backup which has captured the data and started the services again
      # may still be running, and misses what's written since. final-backup must wait for it, and
      # then take a backup of its own rather than join it.
      with subtest("final-backup has what was written while a backup was already running"):
          wait_for_services()
          # The backup is held once it has captured the data and started the services again, which
          # gives Gitea's unit a new run.
          hold = (
              "set -e\n"
              + "before=$(systemctl show --property=InvocationID --value container@gitea)\n"
              + "systemctl start --no-block backup-data.service\n"
              + "until [ \"$(systemctl show --property=InvocationID --value container@gitea)\" != \"$before\" ]; do sleep 0.1; done\n"
              + "systemctl kill --signal=SIGSTOP backup-data.service\n"
          )
          server.succeed(f"timeout 300 sh -c {shlex.quote(hold)}")
          state = server.succeed("systemctl show --property=ActiveState --value backup-data.service").strip()
          assert state == "activating", f"the backup finished before it could be held: it's {state}"
          # Systemd goes on starting the services while the backup is held.
          wait_for_services()
          written_during_backup = "/preserve/radicale/data/written-during-backup"
          server.succeed(f"echo written-during-backup > {written_during_backup}")

          server.succeed(
              "systemd-run --unit=final-backup-check --service-type=oneshot --remain-after-exit --no-block "
              + "sh -c \"$(command -v final-backup) > /tmp/final-backup.out 2> /tmp/final-backup.err\""
          )
          # It must wait for the backup which is held, rather than stop the services.
          server.wait_until_succeeds(
              "grep -q 'waiting for the backup' /tmp/final-backup.err || ! systemctl is-active --quiet container@gitea",
              timeout=120,
          )
          stopped_early = [unit for unit in units if server.execute(f"systemctl is-active --quiet {unit}")[0] != 0]
          server.succeed("systemctl kill --signal=SIGCONT backup-data.service")
          server.wait_until_succeeds(
              "systemctl show --property=ActiveState --value final-backup-check | grep -qxE 'active|failed'",
              timeout=600,
          )
          result = server.succeed("systemctl show --property=Result --value final-backup-check").strip()
          assert result == "success", f"final-backup failed: {server.succeed('cat /tmp/final-backup.err')}"
          snapshot = server.succeed("cat /tmp/final-backup.out").strip()
          status, contents = server.execute(f"{restic} dump {snapshot} /var/lib/backup-staging/files{written_during_backup}")
          assert (status, contents.strip()) == (0, "written-during-backup"), (
              f"final-backup's snapshot {snapshot} lacks what was written while a backup was running: {contents!r}"
          )
          assert stopped_early == [], f"final-backup stopped {stopped_early} while a backup was running"
          [tags] = [s["tags"] for s in json.loads(server.succeed(f"{restic} snapshots --json {snapshot}"))]
          assert "complete" in tags, f"final-backup printed snapshot {snapshot}, which isn't complete: {tags}"
          for unit in units:
              state = server.succeed(f"systemctl show --property=ActiveState --value {unit}").strip()
              assert state in ("inactive", "failed"), f"{unit} is {state} after final-backup"

          server.succeed(f"rm {written_during_backup}")
          server.succeed(f"systemctl start {' '.join(units)}")
          wait_for_services()

      # Creating the admin fails once it exists, which the add-user script must recognise from the
      # error message however Gitea interleaves that with its log lines, which go to the other
      # stream. A stand-in for Gitea writes them in each order. The admin's password already works, so
      # the script mustn't change it, and the stand-in fails anything but creating the admin.
      with subtest("gitea-add-user accepts an admin which already exists"):
          add_user = server.succeed(
              "systemctl -M gitea show --property=ExecStart --value gitea-add-user | grep -o 'path=[^ ;]*' | cut -d= -f2"
          ).strip()
          error_line = "echo 'Command error: CreateUser: user already exists [name: admin]' >&2"
          log_line = "echo '2026/12/06 09:41:30 modules/setting/webhook.go:38:loadWebhookFrom() [E] Deprecation: a log line longer than the error'"
          for first, second in [(error_line, log_line), (log_line, error_line)]:
              stand_in = f"#!/bin/sh\n[ \"$1\" = migrate ] && exit 0\n{first}\n{second}\nexit 1\n"
              # The container's root directory, which it sees as /.
              server.succeed(f"printf %s {shlex.quote(stand_in)} > /var/lib/nixos-containers/gitea/gitea-stand-in")
              server.succeed("chmod +x /var/lib/nixos-containers/gitea/gitea-stand-in")
              server.succeed(
                  "nixos-container run gitea -- env GITEA=/gitea-stand-in GITEA_PORT=${toString s.gitea-container.port} "
                  + f"WOODPECKER_OAUTH_REDIRECT= {add_user}"
              )
          server.succeed("rm /var/lib/nixos-containers/gitea/gitea-stand-in")

      # A secret which is changed and deployed again must reach every service which uses it, even
      # one which applies it elsewhere, as Miniflux's database password is applied to its role.
      with subtest("restarting json-secrets applies changed secrets"):
          age = "${pkgs.age}/bin/age"
          server.succeed(
              f"{age} --decrypt --identity /etc/age-key.txt /etc/secrets.json.age "
              + f"| {jq} '.miniflux.db_password = \"rotated-password\"' "
              + f"| {age} --recipient \"$(${pkgs.age}/bin/age-keygen -y /etc/age-key.txt)\" --output /etc/secrets.json.age.new"
          )
          server.succeed("mv /etc/secrets.json.age.new /etc/secrets.json.age")

          secret_readers = set(json.loads('${builtins.toJSON secretReaders}'))

          def running_since() -> dict[str, int]:
              # When each service which reads the secrets, and each container, last started.
              shown = server.succeed(
                  "systemctl show --property=Id,ActiveState,ExecMainStartTimestampMonotonic "
                  + " ".join(sorted(secret_readers | {f"container@{c}.service" for c in containers}))
              )
              units = [dict(line.split("=", 1) for line in block.splitlines()) for block in shown.strip().split("\n\n")]
              return {
                  u["Id"]: int(u["ExecMainStartTimestampMonotonic"])
                  for u in units
                  if u["ActiveState"] == "active"
              }

          before_restart = running_since()
          # Every service which reads the secrets runs throughout.
          not_running = sorted(secret_readers - before_restart.keys())
          assert not not_running, f"services which read the secrets but weren't running: {not_running}"
          server.succeed("systemctl restart json-secrets")
          # json-secrets queues the restarts without waiting for them.
          server.wait_until_succeeds("test -z \"$(systemctl list-jobs --no-legend)\"", timeout=600)
          after_restart = running_since()
          restarted = {u for u, started in before_restart.items() if after_restart.get(u, started) > started}
          stale = sorted((secret_readers & before_restart.keys()) - restarted)
          disturbed = sorted(restarted - secret_readers)
          stopped = sorted(before_restart.keys() - after_restart.keys())
          assert not (stale or disturbed or stopped), (
              f"once the secrets changed, these read them but didn't restart: {stale}; these don't read them "
              + f"but restarted: {disturbed}; these stopped: {stopped}"
          )
          server.wait_until_succeeds(f"curl --fail --silent {miniflux_api}/me", timeout=300)
          # Miniflux must still work when it next starts, as it does after each backup.
          server.succeed("systemctl restart container@miniflux")
          server.wait_until_succeeds(f"curl --fail --silent {miniflux_api}/me", timeout=300)

      # The admin's password is whatever the secrets say, even once it has been changed. gitea-add-user
      # checks Woodpecker's OAuth application with that password, so changing it mustn't lose the
      # application's credentials, even when Gitea refuses the new password.
      with subtest("gitea-add-user applies a changed admin password and keeps Woodpecker's credentials"):
          def oauth_credentials() -> str:
              return server.succeed(
                  "nixos-container run gitea -- cat /preserve/gitea/data/woodpecker-oauth-id /preserve/gitea/data/woodpecker-oauth-secret"
              )

          admin = server.succeed("cat /run/secrets/gitea_admin_username").strip()

          def status_with(password: str) -> int:
              # The status with which Gitea's API answers the admin signing in with this password.
              return int(server.succeed(
                  "curl --silent --output /dev/null --write-out '%{http_code}' "
                  + f"--user {shlex.quote(f'{admin}:{password}')} {gitea_api}/user"
              ))

          def change_password(password: str) -> str:
              # Changes the admin's password in the secrets, and restarts Gitea's container as each
              # night's backup does, which runs gitea-add-user again. Gives gitea-add-user's result.
              age = "${pkgs.age}/bin/age"
              server.succeed(
                  f"{age} --decrypt --identity /etc/age-key.txt /etc/secrets.json.age "
                  + f"| {jq} --arg password {shlex.quote(password)} '.gitea.admin_password = $password' "
                  + f"| {age} --recipient \"$(${pkgs.age}/bin/age-keygen -y /etc/age-key.txt)\" --output /etc/secrets.json.age.new"
              )
              server.succeed("mv /etc/secrets.json.age.new /etc/secrets.json.age")
              server.succeed("systemctl restart json-secrets")
              server.succeed("systemctl restart container@gitea")
              server.wait_until_succeeds(
                  "exited=$(systemctl -M gitea show --property=ExecMainExitTimestampMonotonic --value gitea-add-user) "
                  + "&& [ \"$exited\" -gt 0 ]",
                  timeout=600,
              )
              return server.succeed("systemctl -M gitea show --property=Result --value gitea-add-user").strip()

          credentials = oauth_credentials()
          old_password = server.succeed("cat /run/secrets/gitea_admin_password").strip()
          assert status_with(old_password) == 200, "the admin can't sign in with the password from the secrets"

          # Gitea refuses passwords shorter than eight characters.
          result = change_password("short")
          assert result != "success", "gitea-add-user succeeded although Gitea refused the password"
          assert oauth_credentials() == credentials, "a refused password lost Woodpecker's OAuth credentials"
          assert (status_with(old_password), status_with("short")) == (200, 401), "a refused password changed the admin's"

          new_password = "rotated-admin-password"
          result = change_password(new_password)
          assert result == "success", f"gitea-add-user's result was {result}"
          assert oauth_credentials() == credentials, "a changed password lost Woodpecker's OAuth credentials"
          assert (status_with(new_password), status_with(old_password)) == (200, 401), "the password didn't change"

      # Woodpecker signs in through Gitea, but restarting Woodpecker mustn't start a Gitea which was
      # stopped on purpose, such as for maintenance.
      with subtest("restarting Woodpecker leaves a stopped Gitea stopped"):
          server.succeed("systemctl stop container@gitea")
          server.succeed("systemctl restart woodpecker-server woodpecker-agent-docker-agent")
          server.wait_until_succeeds("test -z \"$(systemctl list-jobs --no-legend)\"", timeout=300)
          gitea_state = server.succeed("systemctl show --property=ActiveState --value container@gitea").strip()
          server.succeed("systemctl start container@gitea")
          assert gitea_state == "inactive", f"restarting Woodpecker left Gitea's container {gitea_state}"

      # gitea-add-user may take Woodpecker's OAuth application to be gone only when Gitea lists the
      # admin's applications without it. A listing which fails shows nothing, so the credentials must
      # stay, and gitea-add-user must fail. This runs the unit's own script, as its user and with its
      # environment, but with a curl which fails that listing and nothing else.
      with subtest("gitea-add-user keeps Woodpecker's credentials when it can't list the applications"):
          unit_env = server.succeed("systemctl -M gitea show --property=Environment --value gitea-add-user").split()
          [unit_path] = [v.removeprefix("PATH=") for v in unit_env if v.startswith("PATH=")]
          # The unit's PATH has no shell to search it with, but the container shares the host's store.
          real_curl = server.succeed(f"(PATH={unit_path}; command -v curl)").strip()
          failing_curl = (
              "#!/bin/sh\n"
              + "case \"$*\" in *'-X POST'*) ;; *user/applications/oauth2*) exit 22 ;; esac\n"
              + f"exec {real_curl} \"$@\"\n"
          )
          server.succeed("mkdir -p /var/lib/nixos-containers/gitea/failing-curl")
          server.succeed(f"printf %s {shlex.quote(failing_curl)} > /var/lib/nixos-containers/gitea/failing-curl/curl")
          server.succeed("chmod -R a+rx /var/lib/nixos-containers/gitea/failing-curl")
          credentials = oauth_credentials()
          exit_code, output = server.execute(
              "nixos-container run gitea -- runuser -u gitea -- env "
              + " ".join(shlex.quote(v) for v in unit_env)
              + f" PATH=/failing-curl:{unit_path} {add_user}"
          )
          server.succeed("rm -r /var/lib/nixos-containers/gitea/failing-curl")
          assert oauth_credentials() == credentials, f"a failed listing changed Woodpecker's OAuth credentials:\n{output}"
          assert exit_code != 0, f"gitea-add-user succeeded although it couldn't list the applications:\n{output}"

      # gitea-add-user writes the OAuth secret and then the id, and Woodpecker takes the id's presence
      # to mean both are there. A run which stops between the two must leave no id, so that the next
      # run makes a new application rather than keep an id which doesn't match the secret. Here a
      # stand-in for mv fails to put the id in place, after a run found the secret missing.
      with subtest("gitea-add-user never leaves an OAuth id beside a secret it doesn't match"):
          oauth_dir = "/preserve/gitea/data"
          real_mv = server.succeed(f"(PATH={unit_path}; command -v mv)").strip()
          failing_mv = (
              "#!/bin/sh\n"
              + "case \"$*\" in *woodpecker-oauth-id) exit 1 ;; esac\n"
              + f"exec {real_mv} \"$@\"\n"
          )
          server.succeed("mkdir -p /var/lib/nixos-containers/gitea/failing-mv")
          server.succeed(f"printf %s {shlex.quote(failing_mv)} > /var/lib/nixos-containers/gitea/failing-mv/mv")
          server.succeed("chmod -R a+rx /var/lib/nixos-containers/gitea/failing-mv")
          server.succeed(f"rm {oauth_dir}/woodpecker-oauth-secret")
          run_add_user = "nixos-container run gitea -- runuser -u gitea -- env " + " ".join(shlex.quote(v) for v in unit_env)
          exit_code, output = server.execute(f"{run_add_user} PATH=/failing-mv:{unit_path} {add_user}")
          server.succeed("rm -r /var/lib/nixos-containers/gitea/failing-mv")
          id_left, _ = server.execute(f"test -e {oauth_dir}/woodpecker-oauth-id")
          assert (exit_code != 0, id_left != 0) == (True, True), (
              f"after failing to write the id, gitea-add-user exited {exit_code} and "
              + ("removed" if id_left else "left") + f" the old id:\n{output}"
          )
          # The next run makes a whole new pair, and Woodpecker starts with it.
          server.succeed(f"{run_add_user} {add_user}")
          client_id = server.succeed(f"cat {oauth_dir}/woodpecker-oauth-id").strip()
          location = server.wait_until_succeeds(
              "curl --silent --output /dev/null --write-out '%{redirect_url}' "
              + "http://127.0.0.1:${toString s.woodpecker-config.port}/authorize",
              timeout=120,
          )
          query = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query)
          assert query.get("client_id") == [client_id], f"Woodpecker sends people to {location!r}, not to client {client_id}"

      # The PureGym server signs in with the member's email address and PIN, and reports how many
      # people are in each gym, as Prometheus asks for it. The stand-in for PureGym's API answers only
      # to those credentials.
      with subtest("the PureGym server reports a gym's attendance"):
          client.wait_for_unit("puregym-stand-in.service")
          reported = server.wait_until_succeeds(
              "curl --fail --silent 'http://192.168.100.5:${toString s.puregym-container.port}/fullness-prometheus?gym_id=19'",
              timeout=120,
          )
          assert reported == 'fullness{label="Stand In Gym"} 7\n', f"the PureGym server reported {reported!r}"
    '';
  })
