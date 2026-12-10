# Gives every container its own range of host UIDs and GIDs, so that none of its users, root
# included, is a user on the host: root in a container has no power over the host beyond what is
# bind-mounted into it.
#
# The container's files on disk keep the host's ownership. Its root directory, the store and its own
# Nix state are mounted with an ID mapping, rather than chowned into its range, so that turning this
# off again leaves them as they were; if the filesystem can't map IDs, the container fails to start
# rather than being chowned. Bind mounts are ID-mapped too, so that a user in the container reads and
# writes the host's files as the host user of the same number, as when the container shared the
# host's users: the data and secrets the containers share with the host need no change of ownership.
{
  config,
  lib,
  ...
}: let
  ownership = "--private-users-ownership=map";
in {
  options.containers = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      options.bindMounts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule ({name, ...}: {
          # The containers module passes each bind mount to systemd-nspawn as --bind=SOURCE:MOUNT
          # and has no setting for mount options, which nspawn takes as a third colon-separated
          # field; so the option rides on the mount point. A mount with no host path of its own
          # mounts the same path, as the containers module's shorthand has it.
          config.hostPath = lib.mkDefault name;
          config.mountPoint = lib.mkOverride 900 "${name}:idmap";
        }));
      };
      config = {
        privateUsers = "pick";
        extraFlags = [ownership];
      };
    });
  };

  config.assertions = lib.concatLists (lib.mapAttrsToList (container: cfg:
    [
      {
        assertion = cfg.privateUsers == "pick" && lib.filter (lib.hasPrefix "--private-users") cfg.extraFlags == [ownership];
        message = "containers.${container}: every container has its own range of UIDs (privateUsers = \"pick\"), with no --private-users flag but ${ownership}";
      }
    ]
    ++ lib.mapAttrsToList (name: mount: {
      assertion = lib.hasSuffix ":idmap" mount.mountPoint;
      message = "containers.${container}.bindMounts.${name}: give it no mountPoint of its own, so that it's ID-mapped";
    })
    cfg.bindMounts)
  config.containers);
}
