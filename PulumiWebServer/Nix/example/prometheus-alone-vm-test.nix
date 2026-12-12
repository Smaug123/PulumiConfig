# Boots a server whose only service is Prometheus, to check that its exporters start first time at
# boot. They listen on the containers' host address, so they mustn't rely on another service's module,
# or on a container, to put that address on the host before them.
{
  pkgs,
  modules,
}:
pkgs.testers.runNixOSTest ({nodes, ...}: let
  cfg = nodes.server.services.prometheus-container;
  hostAddress = nodes.server.services.container-host-address.address;
in {
  name = "prometheus-alone";

  nodes.server = {lib, ...}: {
    imports = modules;
    services.userconfig.user = "myself";
    services.userconfig.sshKeys = [];
    services.nginx-config.domain = "my.domain.example.com";
    services.nginx-config.email = "me@example.com";
    services.nginx-config.website = pkgs.writeTextDir "index.html" "<p>An example site.</p>";
    services.prometheus-container.enable = true;
    services.prometheus-container.domain-expiry-domains = [];
    services.deployment.stage = "live";
    # Booting the container would put the host address on its link, perhaps before the exporters
    # start; the test starts it only once it has checked them.
    containers.prometheus.autoStart = lib.mkForce false;
    virtualisation.memorySize = 2048;
    # The container's user namespace ID-maps the store, which the store shared from the machine
    # running the test can't be; a store image can.
    virtualisation.useNixStoreImage = true;
    virtualisation.writableStore = false;
    # A store image comes without the Nix database, which the containers module bind-mounts into
    # each container, and which a server always has.
    systemd.tmpfiles.rules = ["d /nix/var/nix/db 0755 root root -"];
    system.stateVersion = "23.05";
  };

  testScript = ''
    import shlex

    exporters = {
        "prometheus-node-exporter.service": "http://${hostAddress}:${toString cfg.node-exporter-port}/metrics",
        "prometheus-nginx-exporter.service": "http://${hostAddress}:9113/metrics",
    }
    server.wait_for_unit("multi-user.target")
    for exporter, url in exporters.items():
        server.wait_for_unit(exporter)
        restarts = server.succeed(f"systemctl show --property=NRestarts --value {exporter}").strip()
        assert restarts == "0", f"systemd started {exporter} again {restarts} times after it failed at boot"
        server.succeed(f"curl --fail --silent --output /dev/null {url}")

    # Prometheus, in its container, scrapes both exporters over the container's link.
    server.succeed("systemctl start container@prometheus.service")
    query = shlex.quote("query=up == 1")
    api = "http://${cfg.containerAddress}:${toString cfg.port}/api/v1/query"

    # The jobs whose targets Prometheus has scraped successfully.
    both = shlex.quote('any(.data.result[]; .metric.job == "node") and any(.data.result[]; .metric.job == "nginx")')
    server.wait_until_succeeds(
        f"curl --fail --silent --get {api} --data-urlencode {query} | ${pkgs.jq}/bin/jq --exit-status {both}",
        timeout=120,
    )
  '';
})
