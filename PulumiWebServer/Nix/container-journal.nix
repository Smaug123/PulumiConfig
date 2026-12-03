{lib, ...}: {
  # Each NixOS container runs its own journald, which doesn't inherit the host's journald settings,
  # so by default it may use up to 10% of the filesystem (capped at 4G). Extend the `containers.<name>`
  # submodule so that every container, including future ones, gets the same cap as the host.
  options.containers = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      config.config.services.journald.settings.Journal.SystemMaxUse = "100M";
    });
  };
}
