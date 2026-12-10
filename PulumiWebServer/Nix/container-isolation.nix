# Gives every container its own range of host UIDs and GIDs, so that none of its users, root
# included, is a user on the host: root in a container has no power over the host beyond what is
# bind-mounted into it.
#
# The container's files on disk keep the host's ownership. Its root directory is mounted with an
# ID mapping, rather than chowned into its range, so that turning this off again leaves them as they
# were; if the filesystem can't map IDs, the container fails to start rather than being chowned.
# Bind mounts are ID-mapped too, so that a user in the container reads and writes the host's files
# as the host user of the same number, as when the container shared the host's users: the data and
# secrets the containers share with the host need no change of ownership.
#
# The flags go to systemd-nspawn directly, rather than through the containers module's
# privateUsers, which would also ID-map /nix/store. A store which can't be ID-mapped, such as a VM
# test's, shared from the machine running it, would then stop every container. Unmapped, the store
# appears in the container as owned by nobody, which is harmless: it's read-only and world-readable.
{
  config,
  lib,
  ...
}: let
  isStorePath = path: path != null && lib.hasPrefix "${builtins.storeDir}/" path;
in {
  options.containers = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      options.bindMounts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule ({
          name,
          config,
          ...
        }: {
          # The containers module passes each bind mount to systemd-nspawn as --bind=SOURCE:MOUNT
          # and has no setting for mount options, which nspawn takes as a third colon-separated
          # field; so the option rides on the mount point. A path in the store is read-only and
          # world-readable, and like the store itself isn't mapped.
          config.mountPoint = lib.mkOverride 900 (
            if isStorePath config.hostPath
            then name
            else "${name}:idmap"
          );
        }));
      };
      config = {
        extraFlags = ["--private-users=pick" "--private-users-ownership=map"];
        # As the containers module allows a container with privateUsers and a private network.
        allowedDevices = [
          {
            node = "/dev/net/tun";
            modifier = "rwm";
          }
        ];
      };
    });
  };

  config.assertions = lib.concatLists (lib.mapAttrsToList (container: cfg:
    [
      {
        assertion = cfg.privateUsers == "no" && lib.elem "--private-users=pick" cfg.extraFlags;
        message = "containers.${container}: every container has its own range of UIDs, from container-isolation.nix's flags rather than privateUsers";
      }
    ]
    ++ lib.mapAttrsToList (name: mount: {
      assertion = mount.hostPath != null && (isStorePath mount.hostPath || lib.hasSuffix ":idmap" mount.mountPoint);
      message = "containers.${container}.bindMounts.${name}: give it a hostPath, and no mountPoint of its own, so that it's ID-mapped";
    })
    cfg.bindMounts)
  config.containers);
}
