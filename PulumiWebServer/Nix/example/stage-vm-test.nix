# Boots the example server at each stage before it goes live, and checks from a client on its network
# that it admits only SSH, and that what it mustn't run can't be started, even by hand. The new server
# which will replace the live one then goes live as a deploy does, by switching to its live
# configuration, which must open its ports and start its backups.
#
# The two servers have the droplet's address, so they run one after the other.
{
  pkgs,
  modules,
}: let
  lib = pkgs.lib;
  harness = import ./vm-harness.nix {inherit pkgs;};
  serverIPv4 = harness.droplet.public.ipv4.address;
  serverIPv6 = harness.droplet.public.ipv6.address;

  server = stage: {lib, ...}: {
    imports = modules ++ [harness.server];
    services.deployment.stage = lib.mkForce stage;
    virtualisation.memorySize = 6144;
    virtualisation.cores = 4;
    virtualisation.diskSize = 4096;
  };
in
  pkgs.testers.runNixOSTest ({nodes, ...}: {
    name = "deployment-stages";

    nodes.rehearsal = server "rehearsal";
    nodes.replacement = {lib, ...}: {
      imports = [(server "pre-live")];
      # What a deploy switches the replacement to once DNS points at it. The priority is above the
      # mkForce which makes the replacement pre-live.
      specialisation.live.configuration.services.deployment.stage = lib.mkOverride 40 "live";
    };
    nodes.client = {
      imports = [harness.client];
      environment.systemPackages = [pkgs.netcat];
    };

    testScript = ''
      # Named here rather than taken from the configuration, so that a module which stops declaring
      # one fails the test.
      external_units = [
          "container@miniflux.service",
          "container@onatrain.service",
          "container@puregym.service",
          "container@robocop.service",
          "container@syncthing.service",
          "woodpecker-agent-docker-agent.service",
          "woodpecker-credentials.service",
          "woodpecker-server.service",
      ]
      # gitea-add-user's credentials would start Woodpecker's server through this.
      rehearsal_only = ["woodpecker-credentials.path"]
      backup_units = ["backup-data.service", "backup-data.timer"]
      syncthing = "${nodes.replacement.containers.syncthing.localAddress}"
      ports = [22, 80, 443, 22000]
      addresses = ["${serverIPv4}", "${serverIPv6}"]

      # The addresses and ports which the client can connect to. A port which the firewall drops
      # takes the whole timeout.
      def reachable() -> set[tuple[str, int]]:
          return {
              (address, port)
              for address in addresses
              for port in ports
              if client.execute(f"nc -z -w 3 {address} {port}")[0] == 0
          }

      only_ssh = {(address, 22) for address in addresses}

      def load_state(machine, unit: str) -> str:
          return machine.succeed(f"systemctl show --property=LoadState --value {unit}").strip()

      def assert_unstartable(machine, units: list[str]) -> None:
          for unit in units:
              state = load_state(machine, unit)
              assert state == "masked", f"{unit} is {state}"
              machine.fail(f"systemctl start {unit}")
              machine.require_unit_state(unit, "inactive")

      def dnat_rules(machine) -> list[str]:
          return [rule for rule in machine.succeed("iptables -w -t nat -S").splitlines() if "-j DNAT" in rule]

      client.start()
      client.wait_for_unit("network-addresses-eth1.service")

      with subtest("a rehearsal admits only SSH, and can't start what would act elsewhere"):
          rehearsal.start()
          # The secrets' unit restarts their consumers, and fails if any is masked.
          rehearsal.wait_for_unit("json-secrets.service")
          rehearsal.wait_for_unit("container@gitea.service")
          rehearsal.wait_for_unit("sshd.service")
          # nginx is listening, so a port the client can't reach is one the firewall drops.
          rehearsal.wait_until_succeeds("nc -z 127.0.0.1 443", timeout=300)
          assert_unstartable(rehearsal, external_units + rehearsal_only + backup_units)
          rehearsal.fail("command -v final-backup")
          assert dnat_rules(rehearsal) == [], f"the rehearsal forwards ports: {dnat_rules(rehearsal)}"
          found = reachable()
          assert found == only_ssh, f"the client reaches {sorted(found)}"
          rehearsal.shutdown()

      with subtest("a replacement admits only SSH, and can't back up"):
          replacement.start()
          replacement.wait_for_unit("json-secrets.service")
          replacement.wait_for_unit("sshd.service")
          for unit in external_units:
              state = load_state(replacement, unit)
              assert state == "loaded", f"{unit} is {state}"
          assert_unstartable(replacement, backup_units)
          replacement.fail("command -v final-backup")
          # nginx and Syncthing are listening, so a port the client can't reach is one the firewall
          # drops or doesn't forward.
          replacement.wait_until_succeeds("nc -z 127.0.0.1 443", timeout=300)
          replacement.wait_until_succeeds(f"nc -z {syncthing} 22000", timeout=300)
          assert dnat_rules(replacement) == [], f"the replacement forwards ports: {dnat_rules(replacement)}"
          found = reachable()
          assert found == only_ssh, f"the client reaches {sorted(found)}"

      with subtest("a replacement which goes live opens its ports and backs up"):
          replacement.succeed("/run/current-system/specialisation/live/bin/switch-to-configuration test")
          replacement.wait_for_unit("backup-data.timer")
          replacement.succeed("command -v final-backup")
          state = load_state(replacement, "backup-data.service")
          assert state == "loaded", f"backup-data.service is {state}"
          assert dnat_rules(replacement) != [], "the live server forwards no ports"
          # Syncthing's port is forwarded over IPv4 only.
          expected = only_ssh | {(address, port) for address in addresses for port in [80, 443]} | {("${serverIPv4}", 22000)}
          # The firewall and NAT are reloaded and restarted after the switch, perhaps not at once.
          client.wait_until_succeeds("nc -z -w 3 ${serverIPv4} 443", timeout=120)
          client.wait_until_succeeds("nc -z -w 3 ${serverIPv4} 22000", timeout=120)
          found = reachable()
          assert found == expected, f"the client reaches {sorted(found)}, not {sorted(expected)}"
    '';
  })
