# Run the collector as the real service account, with no mail server or credentials.
{pkgs}:
pkgs.testers.runNixOSTest {
  name = "dmarc-collection";
  nodes.server = {
    imports = [./collection.nix];
    services.dmarc-collection = {
      enable = true;
      maildir = "/srv/reports";
      maxBytes = 4096;
    };
    system.stateVersion = "25.11";
  };

  testScript = ''
    import json

    server.start()
    server.wait_for_unit("multi-user.target")
    service = "dmarc-collection.service"
    state = "/var/lib/dmarc-collection"
    archive = f"{state}/current/messages"
    record = f"{state}/current/collection.json"

    def collect() -> None:
        server.succeed(f"systemctl start {service}")

    def status() -> str:
        return server.succeed(f"cat {record}")

    with subtest("only the collector group can read deliveries"):
        server.succeed("install -d -m 0750 -g dmarc-collection /srv/reports/new /srv/reports/cur /srv/reports/tmp")
        server.succeed("printf 'private' > /srv/reports/tmp/delivery")
        server.succeed("chown root:dmarc-collection /srv/reports/tmp/delivery")
        server.succeed("chmod 0640 /srv/reports/tmp/delivery")
        server.fail("runuser -u nobody -- ls /srv/reports/new")
        collect()
        assert json.loads(status())["messages"] == 0

    with subtest("completed copies are private and the Maildir remains read-only"):
        server.succeed("mv /srv/reports/tmp/delivery /srv/reports/new/delivery")
        collect()
        first = json.loads(status())
        assert first["mode"] == "review" and first["messages"] == 1 and first["bytes"] == 7
        server.fail(f"runuser -u nobody -- cat {record}")
        server.fail("runuser -u dmarc-collection -- touch /srv/reports/new/other")
        server.succeed(f"cmp /srv/reports/new/delivery {archive}/*.eml")
        server.succeed("mv /srv/reports/new/delivery /srv/reports/cur/delivery:2,S")
        collect()
        server.succeed(f"cmp /srv/reports/cur/delivery:2,S {archive}/*.eml")
        server.succeed(f"test $(stat -Lc %a {state}) = 700 && test $(stat -c %a {archive}/*.eml) = 600")

    with subtest("quota failure preserves the last successful generation"):
        before = status()
        server.succeed("install -m 0640 -g dmarc-collection /dev/null /srv/reports/new/full")
        server.succeed("truncate -s 4096 /srv/reports/new/full")
        server.fail(f"systemctl start {service}")
        assert status() == before
        server.succeed(f"cmp /srv/reports/cur/delivery:2,S {archive}/*.eml")
        server.succeed("truncate -s 10 /srv/reports/new/full")
        collect()
        assert json.loads(status())["messages"] == 2
  '';
}
